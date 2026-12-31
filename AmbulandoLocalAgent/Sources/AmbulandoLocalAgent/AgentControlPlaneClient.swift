import AmbulandoSyncCrypto
import Foundation

/// Persisted pairing state stored exclusively in the host SQLite `settings` table.
/// Never touches the human owner's vault or stores owner secrets.
public struct AgentControlPairing: Codable, Sendable, Equatable {
    public let origin: String
    public let ownerNpub: String
    public let pairedAt: Date

    enum CodingKeys: String, CodingKey {
        case origin
        case ownerNpub = "owner_npub"
        case pairedAt = "paired_at"
    }

    public init(origin: String, ownerNpub: String, pairedAt: Date = Date()) throws {
        guard let normalized = AgentControlValidation.normalizedOrigin(origin) else {
            throw LocalAgentError.message("Control plane pairing requires a valid HTTPS (or loopback test) origin.")
        }
        guard AgentControlBech32.isValidLowercaseNpub(ownerNpub) else {
            throw LocalAgentError.message("Control plane pairing requires a valid lowercase owner_npub.")
        }
        self.origin = normalized
        self.ownerNpub = ownerNpub
        self.pairedAt = pairedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            origin: c.decode(String.self, forKey: .origin),
            ownerNpub: c.decode(String.self, forKey: .ownerNpub),
            pairedAt: c.decode(Date.self, forKey: .pairedAt)
        )
    }
}

public enum AgentControlHostError: LocalizedError, Equatable, Sendable {
    case notPaired
    case cursorExpired
    case accessRevoked(code: String)
    case missingPolicySignature
    case keyUnavailable(epoch: Int)
    case http(status: Int, code: String?, message: String?)

    public var errorDescription: String? {
        switch self {
        case .notPaired: "This device is not paired with an NStack agent control plane."
        case .cursorExpired: "Control plane SSE cursor expired; snapshot required."
        case .accessRevoked(let code): "Device access to the control plane was revoked (\(code))."
        case .missingPolicySignature: "Control plane snapshot is missing the owner's delegation policy signature."
        case .keyUnavailable(let epoch): "Control plane key for epoch \(epoch) is unavailable for this device."
        case .http(let status, let code, let message):
            "Control plane HTTP \(status)" + (code.map { " (\($0))" } ?? "") + (message.map { ": \($0)" } ?? "")
        }
    }
}

/// A verified control-plane snapshot fetched by the headless host, together with the in-memory `K(epoch)`.
public struct VerifiedHostControlSnapshot: Sendable, Equatable {
    public let snapshot: AgentControlSnapshot
    public let epoch: Int
    public let key: Data

    public init(snapshot: AgentControlSnapshot, epoch: Int, key: Data) {
        self.snapshot = snapshot
        self.epoch = epoch
        self.key = key
    }
}

/// Pluggable HTTP/SSE seam for `AgentControlPlaneClient` (production uses `URLSession`, tests inject doubles).
public protocol AgentControlHostTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func stream(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>)
}

/// URLSession's lines sequence can discard empty lines. SSE requires them
/// to dispatch a frame, even when the connection stays open indefinitely.
struct ControlStreamDecoder {
    static let limit = 16 * 1024
    private var line = [UInt8]()
    private var frameSize = 0

    mutating func consume(_ byte: UInt8) throws -> String? {
        guard frameSize < Self.limit else { throw URLError(.dataLengthExceedsMaximum) }
        frameSize += 1
        guard byte == 10 else {
            line.append(byte)
            return nil
        }
        if line.last == 13 { line.removeLast() }
        if line.isEmpty { frameSize = 0 }
        defer { line.removeAll(keepingCapacity: true) }
        guard let text = String(bytes: line, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
        return text
    }

    // A non-SSE HTTP error can be a JSON body without a trailing newline.
    var errorBodyTail: String { String(decoding: line, as: UTF8.self) }
}

public final class URLSessionAgentControlHostTransport: AgentControlHostTransport, @unchecked Sendable {
    private let session: URLSession

    public init(urlSession: URLSession? = nil) {
        if let urlSession {
            self.session = urlSession
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 30
            cfg.timeoutIntervalForResource = 900
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: cfg)
        }
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LocalAgentError.message("Invalid HTTP response from NStack agent control plane.")
        }
        return (data, http)
    }

    public func stream(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LocalAgentError.message("Invalid SSE response from NStack agent control plane.")
        }
        let lineStream = AsyncThrowingStream<String, Error>(bufferingPolicy: .bufferingOldest(512)) { continuation in
            let task = Task {
                do {
                    defer { bytes.task.cancel() }
                    var decoder = ControlStreamDecoder()
                    for try await byte in bytes {
                        guard let line = try decoder.consume(byte) else { continue }
                        switch continuation.yield(line) {
                        case .enqueued: break
                        case .terminated: return
                        default: throw URLError(.dataLengthExceedsMaximum)
                        }
                    }
                    if http.statusCode != 200, !decoder.errorBodyTail.isEmpty {
                        continuation.yield(decoder.errorBodyTail)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                bytes.task.cancel()
            }
        }
        return (http, lineStream)
    }
}

/// Direct headless host client for `/api/v5/agent-control` (Ambulando Spec §3.1.2).
/// Authenticates strictly as `device_npub` (`device-primary`), caches `K(epoch)` in memory only,
/// persists monotonic `epoch` and `policy_rev` floors in SQLite to defeat rollback attacks,
/// and verifies `delegation_policy_sig` against the pinned `owner_npub` before trusting any delegate.
public actor AgentControlPlaneClient {
    public static let pairingSettingKey = "control_plane_pairing"

    public nonisolated let deviceIdentity: LocalAgentIdentity
    public let pairing: AgentControlPairing
    private let database: LocalAgentDatabase
    private let transport: AgentControlHostTransport

    private var revoked = false
    private var onRevocation: (@Sendable () async -> Void)?
    private var revocationKey: String {
        "control_plane_revoked:" + SHA256Hex.of([pairing.origin, pairing.ownerNpub, deviceIdentity.npub])
    }

    func observeRevocation(_ handler: @escaping @Sendable () async -> Void) {
        onRevocation = handler
    }

    func revokeAccess() async {
        // The stream reader can deliver denial before the sync loop consumes it.
        // The loop also handles transports which throw accessRevoked directly.
        guard !revoked else { return }
        revoked = true
        clearCachedKey()
        do { try database.setSetting(revocationKey, value: "1") }
        catch { database.log("error", category: "control-plane", "Could not persist device revocation.") }
        await onRevocation?()
    }

    func requireAccess() throws {
        try Task.checkCancellation()
        let persisted = try database.getSetting(revocationKey)
        if revoked || persisted == "1" {
            clearCachedKey()
            throw AgentControlHostError.accessRevoked(code: "device_revoked")
        }
    }

    var hasCachedKey: Bool { cachedKeyBytes != nil }

    private func checkedError(status: Int, data: Data) async -> AgentControlHostError {
        let error = Self.classifyHTTPError(status: status, data: data)
        if case .accessRevoked = error { await revokeAccess() }
        return error
    }

    private var cachedKeyEpoch: Int?
    private var cachedKeyBytes: Data?

    public init(
        deviceIdentity: LocalAgentIdentity,
        pairing: AgentControlPairing,
        database: LocalAgentDatabase,
        transport: AgentControlHostTransport = URLSessionAgentControlHostTransport()
    ) {
        self.deviceIdentity = deviceIdentity
        self.pairing = pairing
        self.database = database
        self.transport = transport
    }

    deinit {
        if var bytes = cachedKeyBytes {
            bytes.resetBytes(in: 0..<bytes.count)
        }
    }

    public func clearCachedKey() {
        if var bytes = cachedKeyBytes {
            bytes.resetBytes(in: 0..<bytes.count)
        }
        cachedKeyBytes = nil
        cachedKeyEpoch = nil
    }

    private var scopeHash: String {
        SHA256Hex.of([pairing.origin, pairing.ownerNpub])
    }

    private var epochFloorKey: String { "control_plane_epoch_floor:\(scopeHash)" }
    private var policyRevFloorKey: String { "control_plane_policy_rev_floor:\(scopeHash)" }

    public func persistedEpochFloor() throws -> Int {
        guard let raw = try database.getSetting(epochFloorKey), !raw.isEmpty else { return 0 }
        guard let value = Int(raw), value >= 0 else { return Int.max }
        return value
    }

    public func persistedPolicyRevFloor() throws -> Int64 {
        guard let raw = try database.getSetting(policyRevFloorKey), !raw.isEmpty else { return 0 }
        guard let value = Int64(raw), value >= 0 else { return Int64.max }
        return value
    }

    /// Fetches `GET /api/v5/agent-control?owner=<owner_npub>`, enforces monotonic epoch/policy_rev floors,
    /// verifies the owner-signed delegation policy, and unwraps `K(epoch)` into memory.
    public func fetchSnapshot() async throws -> VerifiedHostControlSnapshot {
        var comps = URLComponents(string: pairing.origin + "/api/v5/agent-control")!
        comps.queryItems = [URLQueryItem(name: "owner", value: pairing.ownerNpub)]
        guard let url = comps.url else { throw LocalAgentError.message("Invalid control plane URL.") }

        let req = try signedRequest(url: url, method: "GET", body: nil)
        try requireAccess()
        let (data, http) = try await transport.send(req)
        guard (200..<300).contains(http.statusCode) else {
            throw await checkedError(status: http.statusCode, data: data)
        }

        try requireAccess()
        let snapshot = try JSONDecoder().decode(AgentControlSnapshot.self, from: data)
        guard snapshot.ownerNpub == pairing.ownerNpub else {
            throw LocalAgentError.message("Control plane snapshot owner_npub mismatch.")
        }

        if snapshot.devices.contains(where: { $0.deviceNpub == deviceIdentity.npub && $0.isRevoked }) {
            await revokeAccess()
            throw AgentControlHostError.accessRevoked(code: "device_revoked")
        }

        // Rollback protection against persisted floors.
        let epochFloor = try persistedEpochFloor()
        if snapshot.currentEpoch < epochFloor {
            throw AgentControlCryptoError.rollbackDetected(
                field: "current_epoch",
                incoming: Int64(snapshot.currentEpoch),
                floor: Int64(epochFloor)
            )
        }
        let policyFloor = try persistedPolicyRevFloor()
        if snapshot.policyRev < policyFloor {
            throw AgentControlCryptoError.rollbackDetected(
                field: "policy_rev",
                incoming: snapshot.policyRev,
                floor: policyFloor
            )
        }

        // Independently verify owner's signature on the delegation policy before trusting any delegate.
        guard let policySig = snapshot.delegationPolicySig else {
            throw AgentControlHostError.missingPolicySignature
        }
        guard snapshot.delegationPolicy.policyRev == snapshot.policyRev else {
            throw AgentControlCryptoError.invalidPolicy("snapshot policy_rev disagrees with delegation_policy")
        }
        try AgentControlCrypto.verifyPolicyProof(
            policySig,
            policy: snapshot.delegationPolicy,
            expectedOwnerNpub: pairing.ownerNpub
        )

        let key = try resolveKey(snapshot: snapshot)

        // Persist raised floors only after policy verification & key authentication succeed.
        if snapshot.currentEpoch > epochFloor {
            try database.setSetting(epochFloorKey, value: String(snapshot.currentEpoch))
        }
        if snapshot.policyRev > policyFloor {
            try database.setSetting(policyRevFloorKey, value: String(snapshot.policyRev))
        }

        return VerifiedHostControlSnapshot(snapshot: snapshot, epoch: snapshot.currentEpoch, key: key)
    }

    /// Publishes encrypted and signed device metadata (`PUT /api/v5/agent-control/devices/:deviceNpub`).
    public func publishDeviceMetadata(
        _ metadata: AgentControlDeviceMetadata,
        expectedRev: Int64,
        epoch: Int,
        key: Data
    ) async throws {
        let nextRev = expectedRev + 1
        let aad = try AgentControlAAD(
            ownerNpub: pairing.ownerNpub,
            epoch: epoch,
            slot: .device,
            subjectId: deviceIdentity.npub,
            rev: nextRev
        )
        let plain = try Self.encodeJSON(metadata)
        let enc = try AgentControlCrypto.seal(plain, key: key, aad: aad)
        let sig = try deviceIdentity.signControlPlaneSlotProof(
            envelope: enc,
            ownerNpub: pairing.ownerNpub,
            slot: .device,
            subjectId: deviceIdentity.npub,
            rev: nextRev
        )
        let payload = AgentControlUpsertDeviceRequest(expectedRev: expectedRev, metaEnc: enc, metaSig: sig, wrappedKey: nil)
        let body = try Self.encodeJSON(payload)
        var comps = URLComponents(string: pairing.origin + "/api/v5/agent-control/devices/\(deviceIdentity.npub)")!
        comps.queryItems = [URLQueryItem(name: "owner", value: pairing.ownerNpub)]
        guard let url = comps.url else { throw LocalAgentError.message("Invalid device metadata URL.") }
        let req = try signedRequest(url: url, method: "PUT", body: body)
        try requireAccess()
        let (data, http) = try await transport.send(req)
        guard (200..<300).contains(http.statusCode) else {
            throw await checkedError(status: http.statusCode, data: data)
        }
    }

    /// Publishes encrypted and signed agent runtime status (`PUT /api/v5/agent-control/agents/:agentId/reported`).
    public func publishReported(
        agentId: String,
        expectedReportedRev: Int64,
        payload: AgentControlReportedPayload,
        agentNpub: String?,
        state: AgentControlAgentState,
        epoch: Int,
        key: Data
    ) async throws {
        let nextRev = expectedReportedRev + 1
        let aad = try AgentControlAAD(
            ownerNpub: pairing.ownerNpub,
            epoch: epoch,
            slot: .reported,
            subjectId: agentId,
            rev: nextRev
        )
        let plain = try Self.encodeJSON(payload)
        let enc = try AgentControlCrypto.seal(plain, key: key, aad: aad)
        let sig = try deviceIdentity.signControlPlaneSlotProof(
            envelope: enc,
            ownerNpub: pairing.ownerNpub,
            slot: .reported,
            subjectId: agentId,
            rev: nextRev,
            deviceNpub: deviceIdentity.npub
        )
        let bodyObj = AgentControlPutReportedRequest(
            expectedReportedRev: expectedReportedRev,
            reportedEnc: enc,
            reportedSig: sig,
            agentNpub: agentNpub,
            state: state
        )
        let body = try Self.encodeJSON(bodyObj)
        var comps = URLComponents(string: pairing.origin + "/api/v5/agent-control/agents/\(agentId)/reported")!
        comps.queryItems = [URLQueryItem(name: "owner", value: pairing.ownerNpub)]
        guard let url = comps.url else { throw LocalAgentError.message("Invalid agent reported URL.") }
        let req = try signedRequest(url: url, method: "PUT", body: body)
        try requireAccess()
        let (data, http) = try await transport.send(req)
        guard (200..<300).contains(http.statusCode) else {
            throw await checkedError(status: http.statusCode, data: data)
        }
    }

    /// Opens the live SSE stream (`GET /api/v5/agent-control/stream?cursor=<seq>&owner=<owner_npub>`).
    public func streamEvents(cursor: String? = nil) async throws -> AsyncThrowingStream<AgentControlStreamEvent, Error> {
        var comps = URLComponents(string: pairing.origin + "/api/v5/agent-control/stream")!
        var items = [URLQueryItem(name: "owner", value: pairing.ownerNpub)]
        if let cursor, !cursor.isEmpty {
            items.insert(URLQueryItem(name: "cursor", value: cursor), at: 0)
        }
        comps.queryItems = items
        guard let url = comps.url else { throw LocalAgentError.message("Invalid control plane stream URL.") }
        var req = try signedRequest(url: url, method: "GET", body: nil)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        try requireAccess()
        let (http, lines) = try await transport.stream(req)
        guard http.statusCode == 200 else {
            var collected = ""
            for try await line in lines {
                collected += line
                if collected.utf8.count >= 4096 { break }
            }
            throw await checkedError(status: http.statusCode, data: Data(collected.utf8))
        }

        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(1024)) { continuation in
            let task = Task {
                func emit(_ event: AgentControlStreamEvent) throws {
                    guard case .enqueued = continuation.yield(event) else {
                        throw URLError(.dataLengthExceedsMaximum)
                    }
                }
                var eventName = ""
                var dataLines: [String] = []
                do {
                    for try await line in lines {
                        if line.hasPrefix(":") { continue }
                        if line.isEmpty {
                            let payload = dataLines.joined(separator: "\n")
                            if !eventName.isEmpty, let payloadData = payload.data(using: .utf8) {
                                switch eventName {
                                case "ready":
                                    let obj = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any]
                                    let cur = (obj?["cursor"] as? NSNumber).map { String($0.int64Value) } ?? (obj?["cursor"] as? String)
                                    try emit(.ready(cursor: cur, sessionExpiresAt: obj?["session_expires_at"] as? String))
                                case "event":
                                    if let notice = try? AgentControlStreamNotice.parse(data: payloadData) {
                                        try emit(.event(notice))
                                    }
                                case "session_expired":
                                    let obj = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any]
                                    let cur = (obj?["cursor"] as? NSNumber).map { String($0.int64Value) } ?? (obj?["cursor"] as? String)
                                    try emit(.sessionExpired(cursor: cur))
                                    continuation.finish()
                                    return
                                case "error":
                                    let obj = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any]
                                    let code = (obj?["code"] as? String) ?? (obj?["error"] as? String) ?? "stream_error"
                                    // Do not wait for the consumer to finish a suspended snapshot refresh.
                                    if code == "access_revoked" || code == "device_revoked" {
                                        await self.revokeAccess()
                                    }
                                    try emit(.terminalError(code: code))
                                    continuation.finish()
                                    return
                                default:
                                    break
                                }
                            }
                            eventName = ""
                            dataLines = []
                            continue
                        }
                        if line.hasPrefix("event:") {
                            eventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                        } else if line.hasPrefix("data:") {
                            dataLines.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces))
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Internals

    private func resolveKey(snapshot: AgentControlSnapshot) throws -> Data {
        if cachedKeyEpoch == snapshot.currentEpoch, let cachedKeyBytes {
            return cachedKeyBytes
        }
        guard let wrap = snapshot.myKeyWrap else {
            clearCachedKey()
            throw AgentControlHostError.keyUnavailable(epoch: snapshot.currentEpoch)
        }
        let wrapEpoch = wrap.epoch ?? snapshot.currentEpoch
        guard wrapEpoch == snapshot.currentEpoch else {
            clearCachedKey()
            throw AgentControlHostError.keyUnavailable(epoch: snapshot.currentEpoch)
        }
        let wrapperNpub = wrap.wrapperNpub ?? pairing.ownerNpub
        let unwrapped = try deviceIdentity.unwrapControlPlaneKey(
            wrap.wrappedKey,
            ownerNpub: pairing.ownerNpub,
            epoch: snapshot.currentEpoch,
            wrapperNpub: wrapperNpub
        )
        clearCachedKey()
        cachedKeyEpoch = snapshot.currentEpoch
        cachedKeyBytes = unwrapped
        return unwrapped
    }

    private func signedRequest(url: URL, method: String, body: Data?) throws -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method.uppercased()
        req.httpBody = body
        let auth = try deviceIdentity.controlPlaneAuthorization(
            url: url,
            method: method,
            body: body,
            allowedOrigins: [pairing.origin]
        )
        req.setValue(auth, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private static func classifyHTTPError(status: Int, data: Data) -> AgentControlHostError {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let code = (obj?["code"] as? String) ?? (obj?["error"] as? String)
        let message = obj?["message"] as? String
        if status == 410 && code == "cursor_expired" {
            return .cursorExpired
        }
        if status == 403 && ["device_revoked", "forbidden", "access_revoked"].contains(code ?? "") {
            return .accessRevoked(code: code ?? "forbidden")
        }
        return .http(status: status, code: code, message: message)
    }

    private static func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
