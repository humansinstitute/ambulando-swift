#if DEBUG
import CryptoKit
import Foundation

// Never decoded from worker input. The helper owns a single writer per mutation.
// Production has neither a composition root nor a transfer endpoint.
struct TransferPlan: Equatable, Sendable {
    let scope: RoutineAuthority
    let claim, occurrence, mutation, digest: String
    let size: Int64
    let bucket: String // exact HTTPS origin plus path-style private bucket
}

struct TransferLease: Equatable, Sendable {
    let scope: RoutineAuthority
    let claim, occurrence, previous: String
    let expires: Int64
    var head: RoutineAuthority.Head { .leased(previous: previous, occurrence: occurrence, expires: expires) }
}

// Persist only the public installation proof and immutable pins before sending.
// Never journal the NIP-98 envelope, private part URLs or result bytes.
struct TransferAttempt: Codable, Equatable, Sendable {
    let object, prepared, previous, expiry: String
    let body: Data
}

protocol TransferHost: Sendable {
    associatedtype Device: InstallationProver
    var device: Device { get }
    var now: Int64 { get }
    // Independently verified, contiguous live claim chain. Refresh on changes,
    // including renew responses. Fail closed on stale state or lost authority.
    func current() throws -> TransferLease
    func consent() throws -> RoutineConsent?
    func executor(_ event: NostrEventTemplate) throws -> NostrEvent
    // Authenticated response from exactly this service, URL and request.
    func post(_ request: RoutineAuthorization) async throws -> Data
    func put(_ request: URLRequest, bytes: Data) async throws
    var journal: TransferJournal { get }
    // True only with independent evidence the old predecessor is spent.
    func spent(_ plan: TransferPlan, previous: String) throws -> Bool
}

extension TransferHost {
    func post(_ request: RoutineAuthorization) async throws -> Data {
        try await TransferHTTP().post(request)
    }

    func put(_ request: URLRequest, bytes: Data) async throws {
        try await TransferHTTP().put(request, bytes: bytes)
    }
}

struct RoutineTransfer<H: TransferHost>: Sendable {
    let plan: TransferPlan
    let host: H
    enum Failure: Error { case denied, cleanupPending, uncertain }
    private static var partSize: Int { 8_388_608 }
    private struct View: Decodable {
        let object_id, state, sha256_hex, expires_at: String
        let size_bytes, part_bytes, max_bytes: Int64
        let prepared_id, completed_at: String?
        let parts: [Part]
    }
    private struct Part: Decodable, Equatable {
        let part_number, size_bytes: Int
        let sha256_hex: String
    }
    private struct Ticket: Decodable {
        let url, expires_at: String
        let headers: [String:String]
    }
    private struct Renewal: Decodable { let id, expires_at: String }

    private func valid(_ id: String) -> Bool {
        id.utf8.count == 36 && UUID(uuidString: id)?.uuidString.lowercased() == id
    }

    private func date(_ value: String) throws -> Date {
        try Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    private func live() throws -> TransferLease {
        try Task.checkCancellation()
        let lease = try host.current()
        guard lease.scope == plan.scope, lease.claim == plan.claim, lease.occurrence == plan.occurrence,
              valid(lease.previous), host.now > 0, lease.expires > host.now,
              lease.expires - host.now <= 121 else { throw Failure.denied }
        return lease
    }

    private func authorize(_ op: RoutineOperation, _ lease: TransferLease) throws -> RoutineAuthorization {
        try RoutineAuthentication.offline(scope: plan.scope, head: lease.head).authorize(
            op, occurrence: plan.occurrence, requested: plan.scope, installation: host.device,
            executor: host.executor, consent: host.consent, currentHead: { try live().head }, now: { host.now })
    }

    private func heartbeat() async throws -> String {
        while true {
            let old = try live()
            if old.expires - host.now > 45 {
                try await Task.sleep(for: .seconds(1))
                continue
            }
            let request = try authorize(.renew, old)
            let data = try await host.post(request)
            let response = try JSONDecoder().decode(Renewal.self, from: data)
            let new = try live()
            guard host.now < old.expires, new.previous == response.id, new.previous != old.previous,
                  new.expires > old.expires, new.expires - host.now > 45,
                  Int64(try date(response.expires_at).timeIntervalSince1970) == new.expires else {
                throw Failure.denied
            }
        }
    }

    private func intent(_ previous: String, object: String?) -> [String:Any] {
        let s = plan.scope
        var pins: [String:Any] = [
            "action":"complete", "channel_id":s.channel, "subject_field":"routine_id", "subject_id":s.routine,
            "family":"routine_decisions", "binding_id":s.binding, "decision_id":s.decision,
            "version_id":s.edition, "grant_id":s.grant, "payload_sha256":s.snapshot,
            "occurrence_id":plan.occurrence, "result_sha256":plan.digest, "size_bytes":plan.size,
            "previous_id":previous
        ]
        pins["object_id"] = object
        return pins
    }

    private func envelope(_ body: Data) throws -> RoutineAuthorization {
        let s = plan.scope
        guard let url = URL(string: "\(s.origin)/api/v5/workspaces/\(s.workspace)/apps/\(s.app)/execution/storage"),
              url.scheme == "https", try AgentSigningPolicy.normalizedOrigin(url) == s.origin,
              s.executor != s.owner else { throw Failure.denied }
        let stamp = host.now
        let tags = [["u",url.absoluteString],["method","POST"],["payload",SHA256Hex.of(body)]]
        let event = try host.executor(.init(kind: 27235, tags: tags, content: "", createdAt: stamp))
        guard event.kind == 27235, event.tags == tags, event.content.isEmpty, event.created_at == stamp,
              event.pubkey == NostrKeys.publicKeyHex(npub: s.executor), NostrSerialization.verify(event)
        else { throw Failure.denied }
        return .init(url: url, body: body, authorization: "Nostr " + (try JSONEncoder().encode(event)).base64EncodedString())
    }

    private func call(_ action: String, _ object: String?, _ lease: TransferLease,
                      input: [String:Any]? = nil) async throws -> Data {
        var json: [String:Any] = ["action":action, "intent":intent(lease.previous, object: object)]
        json["input"] = input
        if ["status","sign","abort"].contains(action) { json["staged"] = true }
        guard try live() == lease else { throw Failure.denied }
        let request = try envelope(JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]))
        guard try live() == lease else { throw Failure.denied }
        let data = try await host.post(request)
        _ = try live()
        return data
    }

    private func view(_ data: Data, matching prior: View? = nil, receipt: TransferAttempt? = nil) throws -> View {
        let v = try JSONDecoder().decode(View.self, from: data)
        let expiry = try date(v.expires_at).timeIntervalSince1970
        guard valid(v.object_id), v.sha256_hex == plan.digest, v.size_bytes == plan.size,
              v.part_bytes == Self.partSize, v.max_bytes >= plan.size, v.max_bytes <= 5_368_709_120,
              prior.map({ $0.object_id == v.object_id && $0.expires_at == v.expires_at &&
                  ($0.prepared_id == nil || $0.prepared_id == v.prepared_id) }) ?? true,
              v.prepared_id.map(valid) ?? true else { throw Failure.denied }
        if let receipt {
            guard v.state == "completed", let completed = v.completed_at,
                  try date(completed).timeIntervalSince1970 <= expiry, v.object_id == receipt.object,
                  v.prepared_id == receipt.prepared, v.expires_at == receipt.expiry else { throw Failure.uncertain }
        } else {
            guard expiry > Double(host.now), expiry <= Double(host.now) + 3601, v.completed_at == nil,
                  v.state == "verifying" || (v.state == "uploading" && v.prepared_id == nil) || v.state == "aborted"
            else { throw Failure.denied }
        }
        return v
    }

    private func upload(_ part: Part, bytes: Data, stage: View, uploadID: String?) async throws -> String {
        let lease = try live()
        let data = try await call("sign", stage.object_id, lease, input: [
            "part_number":part.part_number, "size_bytes":part.size_bytes, "sha256_hex":part.sha256_hex
        ])
        let ticket = try JSONDecoder().decode(Ticket.self, from: data)
        let checksum = Data(SHA256.hash(data: bytes)).base64EncodedString()
        let prefix = plan.bucket + "/execution-stage/" + stage.object_id
        guard let url = URL(string: ticket.url), let components = URLComponents(string: ticket.url),
              url.scheme == "https", url.user == nil, url.password == nil, url.fragment == nil,
              ticket.url.hasPrefix(prefix + "?"), url.absoluteString == ticket.url,
              ticket.headers == ["x-amz-checksum-sha256":checksum] else { throw Failure.denied }
        var query: [String:String] = [:]
        for item in components.queryItems ?? [] {
            guard let value = item.value, !value.isEmpty,
                  query.updateValue(value, forKey: item.name.lowercased()) == nil else { throw Failure.denied }
        }
        let expires = try date(ticket.expires_at).timeIntervalSince1970
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let allowed = Set(["partnumber","uploadid","x-amz-algorithm","x-amz-signature","x-amz-credential",
                           "x-amz-signedheaders","x-amz-date","x-amz-expires","x-amz-content-sha256",
                           "x-amz-security-token","x-amz-user-agent","x-id","x-amz-sdk-checksum-algorithm"])
        guard Set(query.keys).isSubset(of: allowed), query["x-id"] == nil || query["x-id"] == "UploadPart",
              query["partnumber"] == String(part.part_number), let id = query["uploadid"],
              uploadID == nil || id == uploadID, query["x-amz-algorithm"] == "AWS4-HMAC-SHA256",
              query["x-amz-signature"]?.count == 64, query["x-amz-credential"] != nil,
              query["x-amz-signedheaders"] == "content-length;host;x-amz-checksum-sha256",
              let start = format.date(from: query["x-amz-date"] ?? "")?.timeIntervalSince1970,
              let ttl = Int(query["x-amz-expires"] ?? ""), (1...900).contains(ttl),
              start <= Double(host.now), start + Double(ttl) > Double(host.now),
              (0..<1).contains(expires - start - Double(ttl)),
              expires <= Double(lease.expires) + 1, expires <= (try date(stage.expires_at)).timeIntervalSince1970,
              try live() == lease else { throw Failure.denied }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.allHTTPHeaderFields = ticket.headers
        request.setValue(String(bytes.count), forHTTPHeaderField: "Content-Length")
        request.httpShouldHandleCookies = false
        request.timeoutInterval = start + Double(ttl) - Double(host.now)
        try await host.put(request, bytes: bytes)
        _ = try live()
        return id
    }

    private func prepare(_ bytes: Data, _ stage: View) async throws -> TransferAttempt {
        let object = stage.object_id
        var state = try view(await call("status", object, live()), matching: stage)
        if state.state == "uploading" {
            var uploadID: String?
            var remaining = state.parts[...]
            for offset in stride(from: 0, to: bytes.count, by: Self.partSize) {
                let block = bytes.subdata(in: offset..<min(offset + Self.partSize, bytes.count))
                let part = Part(part_number: 1 + offset / Self.partSize, size_bytes: block.count,
                                sha256_hex: SHA256Hex.of(block))
                if remaining.first?.part_number == part.part_number {
                    guard remaining.popFirst() == part else { throw Failure.denied }
                } else {
                    uploadID = try await upload(part, bytes: block, stage: stage, uploadID: uploadID)
                }
            }
            guard remaining.isEmpty else { throw Failure.denied }
        }
        while state.prepared_id == nil {
            guard ["uploading","verifying"].contains(state.state) else { throw Failure.denied }
            state = try view(await call("prepare", object, live()), matching: state)
            guard state.state == "verifying" else { throw Failure.denied }
            if state.prepared_id == nil { try await Task.sleep(for: .seconds(2)) }
        }
        let lease = try live()
        let confirmed = try view(await call("status", object, lease), matching: state)
        guard confirmed.state == "verifying", let prepared = confirmed.prepared_id, try live() == lease else {
            throw Failure.denied
        }
        let op = RoutineOperation.publishPrepared(resultSHA256: plan.digest, object: object, size: plan.size,
                                                  preparedID: prepared, previousID: lease.previous)
        let request = try authorize(op, lease)
        return .init(object: object, prepared: prepared, previous: lease.previous,
                     expiry: stage.expires_at, body: request.body)
    }

    // Rebuild and verify the exact public signed body before issuing fresh HTTP
    // authentication. A moved head permits receipt lookup only, never re-signing.
    private func deliver(_ attempt: TransferAttempt) async throws -> String {
        let s = plan.scope
        var expected = intent(attempt.previous, object: attempt.object)
        expected["prepared_id"] = attempt.prepared
        guard [attempt.previous,attempt.object,attempt.prepared].allSatisfy(valid),
              let json = try JSONSerialization.jsonObject(with: attempt.body) as? [String:Any],
              let proof = json["proof"] as? [String:Any], let stamp = proof["created_at"] as? Int64,
              let nonce = Data(hexString: proof["nonce"] as? String ?? ""),
              let sig = Data(hexString: proof["sig"] as? String ?? ""),
              let point = Data(hexString: s.installation) else { throw Failure.denied }
        let challenge = try InstallationChallenge(scope: s, timestamp: stamp, nonce: nonce,
                                                  intent: expected.compactMapValues { $0 as? String }, size: plan.size)
        let verified = try challenge.proof(der: P256.Signing.ECDSASignature(rawRepresentation: sig).derRepresentation,
                                          key: P256.Signing.PublicKey(x963Representation: point))
        let canonical = try JSONSerialization.data(withJSONObject: [
            "action":"complete","intent":expected,"proof":verified
        ], options: [.sortedKeys,.withoutEscapingSlashes])
        guard canonical == attempt.body else { throw Failure.denied }
        func checkDelivery() throws {
            try Task.checkCancellation()
            if try host.spent(plan, previous: attempt.previous) { return }
            let op = RoutineOperation.publishPrepared(resultSHA256: plan.digest, object: attempt.object, size: plan.size,
                                                      preparedID: attempt.prepared, previousID: attempt.previous)
            guard try live().previous == attempt.previous,
                  try host.consent() == RoutineConsent(scope: s, operation: op, occurrence: plan.occurrence),
                  host.now >= stamp, host.now - stamp <= 60,
                  try date(attempt.expiry).timeIntervalSince1970 > Double(host.now) else { throw Failure.denied }
        }
        try checkDelivery()
        let request = try envelope(canonical)
        try checkDelivery()
        let response = try await host.post(request)
        _ = try view(response, receipt: attempt)
        try host.journal.save(nil, for: plan)
        return attempt.object
    }

    private func transfer(_ bytes: Data) async throws -> String {
        guard SHA256Hex.of(bytes) == plan.digest else { throw Failure.denied }
        let data = try await call("stage", nil, live(), input: [
            "client_mutation_id":plan.mutation,"file_name":"private.bin","content_type":"application/octet-stream"
        ])
        let stage = try view(data)
        guard ["uploading","verifying"].contains(stage.state) else { throw Failure.denied }
        let attempt: TransferAttempt
        do {
            attempt = try await prepare(bytes, stage)
            try Task.checkCancellation()
            try host.journal.save(attempt, for: plan)
        } catch {
            // Cancellation of the transfer must not suppress the bounded abort.
            // If authority is gone leave the reservation to NStack's sweeper.
            let cleanup = Task.detached {
                let result = try await call("abort", stage.object_id, live())
                guard try view(result, matching: stage).state == "aborted" else { throw Failure.cleanupPending }
            }
            do { try await cleanup.value } catch { throw Failure.cleanupPending }
            throw error
        }
        return try await deliver(attempt)
    }

    func run(_ bytes: Data) async throws -> String {
        let s = plan.scope
        guard let origin = URL(string: s.origin), origin.scheme == "https",
              try AgentSigningPolicy.normalizedOrigin(origin) == s.origin,
              let bucket = URL(string: plan.bucket), bucket.scheme == "https",
              bucket.path.range(of: #"^/[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$"#, options: .regularExpression) != nil,
              try AgentSigningPolicy.normalizedOrigin(bucket) + bucket.path == plan.bucket,
              [s.workspace,s.channel,s.routine,s.binding,s.decision,s.edition,s.grant,
               plan.claim,plan.occurrence,plan.mutation].allSatisfy(valid),
              [s.app,s.executor,s.owner,s.service].allSatisfy({
                  NostrKeys.publicKeyHex(npub: $0).flatMap(NostrKeys.npub(publicKeyHex:)) == $0
              }), s.suite == InstallationChallenge.suite, s.executor != s.owner,
              let point = Data(hexString: s.installation), SHA256Hex.of(point) == s.fingerprint,
              point.hexString == s.installation, point.count == 65,
              try P256.Signing.PublicKey(x963Representation: point).x963Representation == point,
              [plan.digest,s.snapshot].allSatisfy({ $0.count == 64 && Data(hexString: $0)?.hexString == $0 }),
              (8_388_609...5_368_709_120).contains(plan.size) else { throw Failure.denied }
        if let saved = try host.journal.pending(plan) {
            do { return try await deliver(saved) }
            catch TransferHTTP.Error.spentFence {
                // Only a definitive execution_conflict plus a live successor
                // of this claim rules out an earlier committed completion.
                guard try live().previous != saved.previous, bytes.count == plan.size,
                      SHA256Hex.of(bytes) == plan.digest else { throw Failure.uncertain }
                try host.journal.save(nil, for: plan)
            }
        }
        guard bytes.count == plan.size, bytes.startIndex == 0 else { throw Failure.denied }
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await heartbeat() }
            group.addTask { try await transfer(bytes) }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw Failure.denied }
            return result
        }
    }
}

// The directory is private helper state. A corrupt checkpoint blocks replay.
// The caller serializes access by scope and mutation, including across restarts.
struct TransferJournal: Sendable {
    let directory: URL

    private func file(_ plan: TransferPlan) throws -> URL {
        let s = plan.scope
        let pins = [s.origin,s.service,s.workspace,s.app,s.channel,s.owner,s.executor,s.installation,
                    s.suite,s.fingerprint,s.routine,s.binding,s.decision,s.edition,s.grant,s.snapshot,
                    plan.claim,plan.occurrence,plan.mutation,plan.digest,String(plan.size),plan.bucket]
        let key = SHA256Hex.of(try JSONEncoder().encode(pins))
        return directory.appendingPathComponent(key)
    }

    func pending(_ plan: TransferPlan) throws -> TransferAttempt? {
        do { return try JSONDecoder().decode(TransferAttempt.self, from: Data(contentsOf: file(plan))) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    func save(_ attempt: TransferAttempt?, for plan: TransferPlan) throws {
        let path = try file(plan)
        if let attempt {
            try JSONEncoder().encode(attempt).write(to: path, options: .atomic)
        } else {
            try FileManager.default.removeItem(at: path)
        }
    }
}

// A fresh session per exchange prevents credential, cache and cookie reuse.
// A redirect must never carry a capability or result bytes to another target.
struct TransferHTTP {
    enum Error: Swift.Error { case rejected, spentFence }
    private final class Direct: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private func exchange(_ request: URLRequest, bytes: Data) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = request.timeoutInterval
        let session = URLSession(configuration: config, delegate: Direct(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try Task.checkCancellation()
        guard request.url?.scheme == "https" else { throw Error.rejected }
        let (data, response) = try await session.upload(for: request, from: bytes)
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw Error.rejected }
        if http.statusCode == 409, request.httpMethod == "POST",
           (try? JSONDecoder().decode([String:String].self, from: data))?["code"] == "execution_conflict" {
            throw Error.spentFence
        }
        guard http.statusCode == 200 else { throw Error.rejected }
        return data
    }

    func post(_ request: RoutineAuthorization) async throws -> Data {
        var wire = URLRequest(url: request.url)
        wire.httpMethod = "POST"
        wire.setValue(request.authorization, forHTTPHeaderField: "Authorization")
        wire.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await exchange(wire, bytes: request.body)
    }

    func put(_ request: URLRequest, bytes: Data) async throws {
        _ = try await exchange(request, bytes: bytes)
    }
}
#endif
