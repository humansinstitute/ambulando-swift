import Foundation

// MARK: - Tower agent-activity v2 (tower docs/design/agent_activity_turn_contract.md)
//
// One lifecycle per chat job: `activity_id` (random, stable), `turn_id` (the job id), `session_id` (this host install).
// State changes are durable desired states delivered with a monotonic `sequence` and retried until Tower accepts them;
// terminal writes are always accepted by Tower. Liveness is the v2 lease: set when the lifecycle is created, renewed by
// best-effort heartbeats that are never queued or replayed. Readers show a turn as live only while its lease holds, so a
// silent or stopped host reads as "Stopped responding", never finished. No activity at all means "nothing known"; this
// host never publishes an idle or online signal.

public enum AgentActivityState: String, Sendable, Codable {
    case working
    case waiting
    case completed
    case failed
    case cancelled

    public var isTerminal: Bool { self == .completed || self == .failed || self == .cancelled }

    public static let hostRestartSummary = "Stopped: the Mac agent host restarted during this request. It was not retried automatically."

    var label: String {
        switch self {
        case .working: return "Working on your request"
        case .waiting: return "Waiting for you"
        case .completed: return "Finished"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }
}

/// Immutable JSON object handed to the client actor (plain JSON values only).
public struct ActivityJSON: @unchecked Sendable {
    public let value: [String: Any]
    public init(_ value: [String: Any]) { self.value = value }
}

public struct AgentActivityRecord: Sendable, Equatable {
    public let jobId: String
    public let bindingId: String
    public let activityId: String
    public let turnId: String
    public let sessionId: String
    public let channelId: String
    public let threadId: String
    public let triggerMessageId: String
    public let desiredState: AgentActivityState?
    public let desiredSummary: String
    public let desiredSequence: Int
    public let publishedSequence: Int
    public let leaseEpoch: Int
    public let status: String
    public let lastError: String
}

/// Raw Tower answer for activity writes; 409 bodies carry the canonical `current` snapshot.
public struct TowerActivityResponse: @unchecked Sendable {
    public let status: Int
    public let json: [String: Any]

    var code: String? { (json["code"] as? String) ?? (json["error"] as? String) }
    var snapshot: [String: Any]? { (json["agent_activity"] as? [String: Any]) ?? (json["current"] as? [String: Any]) }
    var snapshotSequence: Int? { (snapshot?["sequence"] as? NSNumber)?.intValue ?? Int(snapshot?["sequence"] as? String ?? "") }
    var leaseEpoch: Int? { (snapshot?["lease_epoch"] as? NSNumber)?.intValue }
    var snapshotState: String? { snapshot?["state"] as? String }

    init(status: Int, json: [String: Any]) { self.status = status; self.json = json }
}

extension NStackAgentClient {
    public func putAgentActivity(binding: WorkspaceEnrollmentBinding, activityId: String, body: ActivityJSON) async throws -> TowerActivityResponse {
        try await executeActivity(binding: binding, method: "PUT", path: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/agent-activities/\(activityId)", body: body.value)
    }

    public func postAgentActivityLease(binding: WorkspaceEnrollmentBinding, activityId: String, body: ActivityJSON) async throws -> TowerActivityResponse {
        try await executeActivity(binding: binding, method: "POST", path: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/agent-activities/\(activityId)/lease", body: body.value)
    }
}

/// Publishes and keeps alive the activity lifecycle of chat jobs. Owned by the host engine.
public actor AgentActivityPublisher {
    public static let leaseTTLSeconds = 180
    public static let heartbeatInterval: Duration = .seconds(60)

    private let db: LocalAgentDatabase
    private let client: NStackAgentClient
    private let agentNpub: String
    private let heartbeatInterval: Duration
    private var heartbeats: [String: Task<Void, Never>] = [:]
    /// In-memory only: heartbeats are best-effort and must never be durably replayed.
    private var leaseSequences: [String: Int] = [:]

    public init(db: LocalAgentDatabase, client: NStackAgentClient, agentNpub: String, heartbeatInterval: Duration = AgentActivityPublisher.heartbeatInterval) {
        self.db = db
        self.client = client
        self.agentNpub = agentNpub
        self.heartbeatInterval = heartbeatInterval
    }

    /// Stable per-install session identity carried by every lifecycle this host creates.
    nonisolated static func sessionId(db: LocalAgentDatabase) throws -> String {
        if let existing = try db.getSetting("activity_session_id"), !existing.isEmpty { return existing }
        let created = "ambulando-local-agent-host:" + UUID().uuidString.lowercased()
        try db.setSetting("activity_session_id", value: created)
        return created
    }

    private func binding(_ id: String) throws -> WorkspaceEnrollmentBinding? {
        try db.listBindings().first(where: { $0.id == id && $0.enabled })
    }

    private static func iso(_ date: Date = Date()) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    /// Records the desired state and tries to deliver it now; failures stay pending for the next cycle.
    public func transition(jobId: String, to state: AgentActivityState, summary: String? = nil) async {
        do {
            guard try db.setActivityDesired(jobId: jobId, state: state, summary: summary ?? state.label) != nil else { return }
        } catch {
            db.log("warn", category: "activity", "Could not record activity state for \(jobId): \(error.localizedDescription)")
            return
        }
        await deliver(jobId: jobId)
        if state == .working, let current = try? db.activity(jobId: jobId),
           current.desiredState == .working, current.status != "abandoned" { startHeartbeat(jobId: jobId) }
        if state.isTerminal { stopHeartbeat(jobId: jobId) }
    }

    /// PG appends commentary to the same turn on a higher-sequence working PUT.
    /// Never resume an approval, revive a stopped job or override a terminal state.
    func progress(jobId: String, update: LocalAgentProgress) async {
        guard !Task.isCancelled, let current = try? db.activity(jobId: jobId),
              current.desiredState == .working, current.status != "abandoned",
              current.desiredSummary != update.text else { return }
        await transition(jobId: jobId, to: .working, summary: update.text)
    }

    /// Delivers every pending desired state (after a failed attempt or a host restart).
    @discardableResult
    public func flushPending() async -> Int {
        var delivered = 0
        for record in (try? db.pendingActivities()) ?? [] {
            if await deliver(jobId: record.jobId) { delivered += 1 }
        }
        return delivered
    }

    private struct Delivery: Hashable {
        let job: String
        let sequence: Int
    }
    private var inFlight = Set<Delivery>()

    /// One PUT of the desired state. A stale sequence is raised past Tower's current one and retried once.
    @discardableResult
    func deliver(jobId: String, retryingStale: Bool = true) async -> Bool {
        guard let record = try? db.activity(jobId: jobId), record.status == "pending", let state = record.desiredState,
              let binding = try? binding(record.bindingId) else { return false }
        // flushPending can re-enter while a live transition awaits its PUT.
        // Coalesce only this revision, leaving subsequent states deliverable.
        let delivery = Delivery(job: jobId, sequence: record.desiredSequence)
        guard inFlight.insert(delivery).inserted else { return false }
        defer { inFlight.remove(delivery) }
        var body: [String: Any] = [
            "channel_id": record.channelId,
            "thread_id": record.threadId,
            "trigger_message_id": record.triggerMessageId,
            "turn_id": record.turnId,
            "session_id": record.sessionId,
            "agent_npub": agentNpub,
            "state": state.rawValue,
            "visibility": "user_visible",
            "sequence": record.desiredSequence,
            "label": state.label,
            "summary": record.desiredSummary,
            "contract": "agent-activity/v2",
            "observed_at": Self.iso(),
            "expires_in_seconds": Self.leaseTTLSeconds,
        ]
        if state == .working, record.desiredSummary != state.label {
            body["body"] = record.desiredSummary
        }
        let response: TowerActivityResponse
        do {
            response = try await client.putAgentActivity(binding: binding, activityId: record.activityId, body: ActivityJSON(body))
        } catch {
            db.log("warn", category: "activity", "Activity delivery for \(jobId) deferred: \(SecretRedactor.redact(error.localizedDescription))")
            return false
        }
        switch (response.status, response.code) {
        case (200...299, _):
            try? db.markActivityPublished(jobId: jobId, sequence: record.desiredSequence, leaseEpoch: response.leaseEpoch)
            return true
        case (409, "stale_agent_activity_sequence"):
            if let current = response.snapshotSequence, retryingStale {
                try? db.raiseActivitySequence(jobId: jobId, above: current)
                return await deliver(jobId: jobId, retryingStale: false)
            }
            return false
        case (409, "agent_activity_terminal"):
            // Already finished on Tower (an earlier delivery of our terminal write, or a terminal it accepted); nothing more to send.
            try? db.markActivityPublished(jobId: jobId, sequence: Int.max / 2, leaseEpoch: nil)
            stopHeartbeat(jobId: jobId)
            return true
        case (400, _), (403, _), (404, _), (409, "agent_activity_turn_identity_mismatch"):
            try? db.abandonActivity(jobId: jobId, error: "\(response.status) \(response.code ?? "")")
            db.log("warn", category: "activity", "Activity for \(jobId) refused permanently: \(response.status) \(response.code ?? "")")
            stopHeartbeat(jobId: jobId)
            return false
        default:
            db.log("warn", category: "activity", "Activity delivery for \(jobId) deferred: \(response.status) \(response.code ?? "")")
            return false
        }
    }

    // MARK: Lease heartbeats (best-effort, never replayed)

    private func startHeartbeat(jobId: String) {
        guard heartbeats[jobId] == nil else { return }
        let interval = heartbeatInterval
        heartbeats[jobId] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { return }
                guard let self, await self.heartbeat(jobId: jobId) else { return }
            }
        }
    }

    private func stopHeartbeat(jobId: String) {
        heartbeats.removeValue(forKey: jobId)?.cancel()
        leaseSequences.removeValue(forKey: jobId)
    }

    public func stopAllHeartbeats() {
        for task in heartbeats.values { task.cancel() }
        heartbeats.removeAll()
        leaseSequences.removeAll()
    }

    /// One renewal. Returns false when renewal should stop (terminal or permanently refused).
    @discardableResult
    func heartbeat(jobId: String) async -> Bool {
        guard let record = try? db.activity(jobId: jobId), let state = record.desiredState, !state.isTerminal, record.status != "abandoned",
              let binding = try? binding(record.bindingId) else { return false }
        guard record.publishedSequence > 0, record.leaseEpoch > 0 else {
            // The lifecycle has not reached Tower yet; deliver the state instead (that create sets the lease).
            await deliver(jobId: jobId)
            return true
        }
        let next = (leaseSequences[jobId] ?? 0) + 1
        leaseSequences[jobId] = next
        let base: [String: Any] = ["turn_id": record.turnId, "session_id": record.sessionId, "agent_npub": agentNpub]
        var renew = base
        renew["action"] = "renew"
        renew["lease_epoch"] = record.leaseEpoch
        renew["lease_sequence"] = next
        renew["observed_at"] = Self.iso()
        renew["expires_in_seconds"] = Self.leaseTTLSeconds
        guard let response = try? await client.postAgentActivityLease(binding: binding, activityId: record.activityId, body: ActivityJSON(renew)) else { return true }
        switch (response.status, response.code) {
        case (200...299, _):
            return true
        case (409, "agent_activity_lease_expired"):
            // The host is alive and still running this job: reopen the lease live with a fresh single-use challenge.
            return await resume(record: record, binding: binding, base: base)
        case (409, "stale_lease_epoch"):
            if let epoch = response.leaseEpoch { try? db.setActivityLeaseEpoch(jobId: jobId, epoch: epoch) }
            return true
        case (409, "stale_lease_sequence"):
            // Adopt Tower's sequence (the in-memory counter restarts with the process); the next renewal goes above it.
            if let seq = (response.snapshot?["lease_sequence"] as? NSNumber)?.intValue { leaseSequences[jobId] = seq }
            return true
        case (409, "agent_activity_terminal"), (404, _), (403, _):
            return false
        default:
            return true
        }
    }

    private func resume(record: AgentActivityRecord, binding: WorkspaceEnrollmentBinding, base: [String: Any]) async -> Bool {
        var ask = base
        ask["action"] = "resume_challenge"
        guard let challengeResponse = try? await client.postAgentActivityLease(binding: binding, activityId: record.activityId, body: ActivityJSON(ask)),
              (200...299).contains(challengeResponse.status),
              let offer = challengeResponse.json["challenge"] as? [String: Any],
              let challenge = offer["value"] as? String else { return true }
        let epoch = (offer["next_lease_epoch"] as? NSNumber)?.intValue ?? ((challengeResponse.leaseEpoch ?? record.leaseEpoch) + 1)
        var resume = base
        resume["action"] = "resume"
        resume["challenge"] = challenge
        resume["lease_epoch"] = epoch
        resume["observed_at"] = Self.iso()
        resume["expires_in_seconds"] = Self.leaseTTLSeconds
        if let resumed = try? await client.postAgentActivityLease(binding: binding, activityId: record.activityId, body: ActivityJSON(resume)), (200...299).contains(resumed.status) {
            try? db.setActivityLeaseEpoch(jobId: record.jobId, epoch: resumed.leaseEpoch ?? epoch)
            leaseSequences[record.jobId] = 0
        }
        return true
    }
}
