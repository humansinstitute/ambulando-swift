import Foundation

/// Coordinates background manual Routine pickup (`MacRoutineExecution.receiveRequests`):
/// - Coalesces overlapping triggers (periodic 30s timer, unlock, activation, enrollment, workspace changes).
/// - Skips ineligible states (locked, fixture, no agent account, no eligible workspaces, unenrolled key) without
///   unnecessary IPC or signed network requests.
/// - Applies bounded exponential backoff on failing or unsupported workspaces while keeping cursors intact and
///   recovering immediately when eligibility changes.
/// - Maintains 30-second healthy remote pickup where no push/wake signal exists.
public actor RoutineRequestReceiver {
    public struct WorkspaceTarget: Sendable, Equatable {
        public let boundary: WorkspaceBoundary
        public let eligible: Bool

        public init(boundary: WorkspaceBoundary, eligible: Bool = true) {
            self.boundary = boundary
            self.eligible = eligible
        }
    }

    public enum PollOutcome: Sendable, Equatable {
        case healthy(nextCursor: String?)
        case failed(stage: String)
        case transientFailure
        case unsupportedOrDenied
    }

    public enum StepResult: Sendable, Equatable {
        case waitIndefinitely
        case wait(Duration)
    }

    public struct Config: Sendable, Equatable {
        public var healthyInterval: Duration
        public var transientBaseBackoff: Duration
        public var transientMaxBackoff: Duration
        public var unsupportedBaseBackoff: Duration
        public var unsupportedMaxBackoff: Duration
        public var fingerprintBaseBackoff: Duration
        public var fingerprintMaxBackoff: Duration

        public init(
            healthyInterval: Duration = .seconds(30),
            transientBaseBackoff: Duration = .seconds(30),
            transientMaxBackoff: Duration = .seconds(300),
            unsupportedBaseBackoff: Duration = .seconds(120),
            unsupportedMaxBackoff: Duration = .seconds(900),
            fingerprintBaseBackoff: Duration = .seconds(30),
            fingerprintMaxBackoff: Duration = .seconds(300)
        ) {
            self.healthyInterval = healthyInterval
            self.transientBaseBackoff = transientBaseBackoff
            self.transientMaxBackoff = transientMaxBackoff
            self.unsupportedBaseBackoff = unsupportedBaseBackoff
            self.unsupportedMaxBackoff = unsupportedMaxBackoff
            self.fingerprintBaseBackoff = fingerprintBaseBackoff
            self.fingerprintMaxBackoff = fingerprintMaxBackoff
        }
    }

    private struct WorkspaceState: Sendable {
        var cursor: String?
        var lastSuccess: Date?
        var problem: String?
        var failures: Int = 0
        var nextAllowedAt: ContinuousClock.Instant?
    }

    private let config: Config
    private let now: @Sendable () -> ContinuousClock.Instant
    private let wakeup = AgentCycleWakeup()
    private var states: [WorkspaceBoundary: WorkspaceState] = [:]
    private var lastFingerprint: String?
    private var fingerprintFailures: Int = 0
    private var nextFingerprintAt: ContinuousClock.Instant?
    private var passRunning = false
    private var rerunRequested = false

    public init(
        config: Config = Config(),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.config = config
        self.now = now
    }

    public static func classify(_ error: Error) -> PollOutcome {
        if let err = error as? FreshCoreError {
            if let status = err.status, [400, 403, 404, 405, 501].contains(status) {
                return .unsupportedOrDenied
            }
            if ["standard_workspace_required", "routine_profile_unavailable", "device_request_denied"].contains(err.code) {
                return .unsupportedOrDenied
            }
            return .transientFailure
        }
        if case TowerError.http(let status, _, _) = error, [400, 403, 404, 405, 501].contains(status) {
            return .unsupportedOrDenied
        }
        return .transientFailure
    }

    private static func backoff(base: Duration, cap: Duration, failures: Int) -> Duration {
        let shift = min(max(0, failures - 1), 6)
        let candidate = base * Int64(1 << shift)
        return candidate > cap ? cap : candidate
    }

    /// Coalesced check request (e.g. app activation). Respects healthy spacing and active backoffs.
    public func notifyCheck() async {
        if passRunning { rerunRequested = true }
        await wakeup.wake()
    }

    /// Eligibility changed (enrollment, revocation, workspace added/enabled, account changed, key replaced).
    /// Clears backoff for the affected workspace (or all workspaces if nil) and wakes immediately.
    public func notifyEligibilityChanged(boundary: WorkspaceBoundary? = nil) async {
        fingerprintFailures = 0
        nextFingerprintAt = nil
        if let boundary {
            states[boundary]?.failures = 0
            states[boundary]?.nextAllowedAt = nil
        } else {
            for key in states.keys {
                states[key]?.failures = 0
                states[key]?.nextAllowedAt = nil
            }
        }
        if passRunning { rerunRequested = true }
        await wakeup.wake()
    }

    /// Resets all cached cursors and backoffs (lock or sign-out).
    public func reset() async {
        states.removeAll()
        lastFingerprint = nil
        fingerprintFailures = 0
        nextFingerprintAt = nil
        rerunRequested = false
        await wakeup.wake()
    }

    public func health(for boundary: WorkspaceBoundary) -> (lastSuccess: Date?, problem: String?) {
        let state = states[boundary]
        return (state?.lastSuccess, fingerprintFailures > 0 ? "Check this Mac’s device enrolment" : state?.problem)
    }

    public func cursor(for boundary: WorkspaceBoundary) -> String? {
        states[boundary]?.cursor
    }

    public func failureCount(for boundary: WorkspaceBoundary) -> Int {
        states[boundary]?.failures ?? 0
    }

    /// Runs one coalesced check pass over currently eligible workspaces, returning how long the loop should wait next.
    /// Concurrent callers coalesce into the active pass (triggering at most one follow-up pass if needed).
    public func step(
        globallyEligible: Bool,
        targets: [WorkspaceTarget],
        fingerprint: @escaping @Sendable () async -> String?,
        poll: @escaping @Sendable (WorkspaceBoundary, String, String?) async -> PollOutcome
    ) async -> StepResult {
        if passRunning {
            rerunRequested = true
            return .wait(.zero)
        }
        passRunning = true
        defer { passRunning = false }

        let eligibleTargets = targets.filter(\.eligible)
        let activeSet = Set(eligibleTargets.map(\.boundary))
        // Drop state for removed/disabled workspaces so re-enabling them later recovers cleanly.
        states = states.filter { activeSet.contains($0.key) }

        guard globallyEligible, !eligibleTargets.isEmpty else {
            fingerprintFailures = 0
            nextFingerprintAt = nil
            return .waitIndefinitely
        }

        let current = now()
        if let retryAt = nextFingerprintAt, current < retryAt {
            return .wait(retryAt - current)
        }

        // Only resolve the local installation key when at least one workspace is actually due for a poll.
        let dueTargets = eligibleTargets.filter { target in
            guard let nextAt = states[target.boundary]?.nextAllowedAt else { return true }
            return current >= nextAt
        }
        guard !dueTargets.isEmpty else {
            return nextWait(for: eligibleTargets, now: current)
        }

        guard let key = await fingerprint() else {
            fingerprintFailures += 1
            let wait = Self.backoff(base: config.fingerprintBaseBackoff, cap: config.fingerprintMaxBackoff,
                                    failures: fingerprintFailures)
            nextFingerprintAt = now() + wait
            return .wait(wait)
        }
        fingerprintFailures = 0
        nextFingerprintAt = nil
        if let previous = lastFingerprint, previous != key {
            // Key replaced: clear stale cursors and backoffs so every workspace recovers immediately.
            states.removeAll()
        }
        lastFingerprint = key

        for target in dueTargets {
            guard !Task.isCancelled else { break }
            let boundary = target.boundary
            let currentNow = now()
            if let nextAt = states[boundary]?.nextAllowedAt, currentNow < nextAt { continue }
            let existingCursor = states[boundary]?.cursor
            let outcome = await poll(boundary, key, existingCursor)
            let finishedAt = now()
            var state = states[boundary] ?? WorkspaceState()
            switch outcome {
            case .healthy(let nextCursor):
                state.lastSuccess = Date()
                state.problem = nil
                state.cursor = nextCursor
                state.failures = 0
                state.nextAllowedAt = finishedAt + config.healthyInterval
            case .transientFailure, .failed:
                if case .failed(let stage) = outcome { state.problem = stage }
                else { state.problem = "Request check failed. Retrying automatically." }
                state.failures += 1
                let wait = Self.backoff(base: config.transientBaseBackoff, cap: config.transientMaxBackoff,
                                        failures: state.failures)
                state.nextAllowedAt = finishedAt + wait
            case .unsupportedOrDenied:
                state.problem = "Check workspace permissions and Routine support"
                state.failures += 1
                let wait = Self.backoff(base: config.unsupportedBaseBackoff, cap: config.unsupportedMaxBackoff,
                                        failures: state.failures)
                state.nextAllowedAt = finishedAt + wait
            }
            states[boundary] = state
        }

        return nextWait(for: eligibleTargets, now: now())
    }

    private func nextWait(for targets: [WorkspaceTarget], now current: ContinuousClock.Instant) -> StepResult {
        var earliest: ContinuousClock.Instant?
        for target in targets {
            let nextAt = states[target.boundary]?.nextAllowedAt ?? current
            if let existing = earliest {
                if nextAt < existing { earliest = nextAt }
            } else {
                earliest = nextAt
            }
        }
        guard let earliest else { return .waitIndefinitely }
        let delta = earliest - current
        return .wait(delta > .zero ? delta : .zero)
    }

    /// Runs the event-driven receiver loop until `isRunning()` becomes false or the task is cancelled.
    public func runLoop(
        isRunning: @escaping @Sendable () async -> Bool,
        snapshot: @escaping @Sendable () async -> (globallyEligible: Bool, targets: [WorkspaceTarget]),
        fingerprint: @escaping @Sendable () async -> String?,
        poll: @escaping @Sendable (WorkspaceBoundary, String, String?) async -> PollOutcome,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        while !Task.isCancelled {
            guard await isRunning() else { return }
            rerunRequested = false
            let (eligible, targets) = await snapshot()
            let next = await step(globallyEligible: eligible, targets: targets, fingerprint: fingerprint, poll: poll)
            guard !Task.isCancelled, await isRunning() else { return }
            if rerunRequested { continue }
            switch next {
            case .waitIndefinitely:
                // A runtime can finish bootstrapping without changing its workspace ID.
                // Recheck local eligibility even if no activation or enrollment signal arrives.
                await wakeup.wait(for: config.healthyInterval, sleep: sleep)
            case .wait(let duration):
                if duration > .zero {
                    await wakeup.wait(for: duration, sleep: sleep)
                }
            }
        }
    }
}
