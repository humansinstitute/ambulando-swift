import Foundation

/// Event-driven wakeup that replaces 1 Hz polling loops. Supports either a bounded wait (`wait(for:)`)
/// or an indefinite wait (`waitUntilWoken()`), waking immediately when `wake()` is called or the task is cancelled.
public actor AgentCycleWakeup {
    private var pendingWake = false
    private var waiter: CheckedContinuation<Void, Never>?

    public init() {}

    public func wake() {
        if let waiter {
            self.waiter = nil
            waiter.resume()
        } else {
            pendingWake = true
        }
    }

    public func consumePendingWake() -> Bool {
        let wasPending = pendingWake
        pendingWake = false
        return wasPending
    }

    private func installWaiter(_ continuation: CheckedContinuation<Void, Never>) {
        if pendingWake {
            pendingWake = false
            continuation.resume()
        } else {
            waiter = continuation
        }
    }

    private func cancelWaiter() {
        if let waiter {
            self.waiter = nil
            waiter.resume()
        }
    }

    /// Suspends until `wake()` is called, `duration` elapses, or the current task is cancelled.
    /// Issues at most one `sleep(duration)` call per wait (no periodic 1 Hz ticks).
    public func wait(
        for duration: Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        guard !Task.isCancelled else { return }
        if pendingWake {
            pendingWake = false
            return
        }
        guard duration > .zero else { return }
        let timer = Task { [weak self] in
            do {
                try await sleep(duration)
                await self?.cancelWaiter()
            } catch {}
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                self.installWaiter(continuation)
            }
        } onCancel: {
            timer.cancel()
            Task { await self.cancelWaiter() }
        }
    }

    /// Suspends with no timer until `wake()` is called or the current task is cancelled.
    public func waitUntilWoken() async {
        guard !Task.isCancelled else { return }
        if pendingWake {
            pendingWake = false
            return
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                self.installWaiter(continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter() }
        }
    }
}

/// Coalesces overlapping live reads of workspace devices and storage-7 rows across the Mac owner session
/// (`MacAgentDefinitions`) and the remote agent editor (`MacRemoteAgentEditor`), as well as repeated reads
/// within a single owner-session pass (`syncOffer`, `reconcile`, `currentOffer`).
///
/// Always scoped by full `WorkspaceBoundary` (origin, signer, app, workspace) and `ownerActorId`.
/// Mutations invalidate immediately; explicit forced refreshes bypass the short reuse window while still
/// deduplicating concurrent in-flight requests.
public actor AgentWorkspaceReadCoordinator {
    struct RowsKey: Hashable, Sendable {
        let boundary: WorkspaceBoundary
        let ownerActorId: String
    }

    struct Cached<Value: Sendable>: Sendable {
        let value: Value
        let fetchedAt: ContinuousClock.Instant
    }

    private let now: @Sendable () -> ContinuousClock.Instant
    private let defaultMaxAge: Duration
    private var inFlightDevices: [WorkspaceBoundary: Task<[WorkspaceRoutineDevice], Error>] = [:]
    private var cachedDevices: [WorkspaceBoundary: Cached<[WorkspaceRoutineDevice]>] = [:]
    private var inFlightRows: [RowsKey: Task<AgentWorkspaceRows, Error>] = [:]
    private var cachedRows: [RowsKey: Cached<AgentWorkspaceRows>] = [:]

    public init(
        maxAge: Duration = .seconds(5),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.defaultMaxAge = maxAge
        self.now = now
    }

    public func devices(
        for boundary: WorkspaceBoundary,
        force: Bool = false,
        maxAge: Duration? = nil,
        fetch: @escaping @Sendable () async throws -> [WorkspaceRoutineDevice]
    ) async throws -> [WorkspaceRoutineDevice] {
        let ageLimit = maxAge ?? defaultMaxAge
        let current = now()
        if !force, let cached = cachedDevices[boundary], current - cached.fetchedAt <= ageLimit {
            return cached.value
        }
        if let running = inFlightDevices[boundary] {
            return try await running.value
        }
        let task = Task { try await fetch() }
        inFlightDevices[boundary] = task
        do {
            let value = try await task.value
            inFlightDevices[boundary] = nil
            cachedDevices[boundary] = Cached(value: value, fetchedAt: now())
            return value
        } catch {
            inFlightDevices[boundary] = nil
            throw error
        }
    }

    public func rows(
        for boundary: WorkspaceBoundary,
        ownerActorId: String,
        force: Bool = false,
        maxAge: Duration? = nil,
        fetch: @escaping @Sendable () async throws -> AgentWorkspaceRows
    ) async throws -> AgentWorkspaceRows {
        let key = RowsKey(boundary: boundary, ownerActorId: ownerActorId.lowercased())
        let ageLimit = maxAge ?? defaultMaxAge
        let current = now()
        if !force, let cached = cachedRows[key], current - cached.fetchedAt <= ageLimit {
            return cached.value
        }
        if let running = inFlightRows[key] {
            return try await running.value
        }
        let task = Task { try await fetch() }
        inFlightRows[key] = task
        do {
            let value = try await task.value
            inFlightRows[key] = nil
            cachedRows[key] = Cached(value: value, fetchedAt: now())
            return value
        } catch {
            inFlightRows[key] = nil
            throw error
        }
    }

    public func invalidateRows(for boundary: WorkspaceBoundary, ownerActorId: String) {
        let key = RowsKey(boundary: boundary, ownerActorId: ownerActorId.lowercased())
        cachedRows[key] = nil
    }

    public func invalidate(boundary: WorkspaceBoundary) {
        cachedDevices[boundary] = nil
        cachedRows = cachedRows.filter { $0.key.boundary != boundary }
    }

    public func invalidateAll() {
        cachedDevices.removeAll()
        cachedRows.removeAll()
    }
}

/// Wraps an `AgentDefinitionStore` so reads coalesce through `AgentWorkspaceReadCoordinator` and every write
/// immediately invalidates the workspace's cached rows snapshot.
public struct CoalescedAgentDefinitionStore<Base: AgentDefinitionStore>: AgentDefinitionStore {
    public let base: Base
    public let boundary: WorkspaceBoundary
    public let ownerActorId: String
    public let coordinator: AgentWorkspaceReadCoordinator
    public let forceReads: Bool

    public init(base: Base, boundary: WorkspaceBoundary, ownerActorId: String,
                coordinator: AgentWorkspaceReadCoordinator, forceReads: Bool = false) {
        self.base = base
        self.boundary = boundary
        self.ownerActorId = ownerActorId.lowercased()
        self.coordinator = coordinator
        self.forceReads = forceReads
    }

    public func rows() async throws -> AgentWorkspaceRows {
        try await coordinator.rows(for: boundary, ownerActorId: ownerActorId, force: forceReads) {
            try await base.rows()
        }
    }

    public func insertEdition(_ edition: AgentEdition) async throws {
        try await base.insertEdition(edition)
        await coordinator.invalidateRows(for: boundary, ownerActorId: ownerActorId)
    }

    public func insertStatus(_ status: AgentStatus) async throws {
        try await base.insertStatus(status)
        await coordinator.invalidateRows(for: boundary, ownerActorId: ownerActorId)
    }

    public func saveMachine(_ offer: AgentMachineOffer, existingId: String?) async throws {
        try await base.saveMachine(offer, existingId: existingId)
        await coordinator.invalidateRows(for: boundary, ownerActorId: ownerActorId)
    }
}

extension CoalescedAgentDefinitionStore: RemoteAgentEditorStore where Base: RemoteAgentEditorStore {
    public func insertGrant(granteeId: String) async throws {
        try await base.insertGrant(granteeId: granteeId)
        await coordinator.invalidateRows(for: boundary, ownerActorId: ownerActorId)
    }

    public func deleteGrant(rowId: String) async throws {
        try await base.deleteGrant(rowId: rowId)
        await coordinator.invalidateRows(for: boundary, ownerActorId: ownerActorId)
    }
}

/// Per-cycle model catalogue reuse + per-workspace gating for `MacAgentDefinitions`.
///
/// Key invariants:
/// - Managed relay model catalogue is fetched at most once per cycle and reused across all enabled workspaces.
/// - Unsupported (non-Routines / E1 / denied) workspaces back off with bounded exponential delay.
/// - Revoked or unenrolled devices clear cached state immediately and skip model reporting and storage-7 work.
/// - Pre-storage-7 workspaces (`agents_profile_unavailable`) STILL perform bootstrap model reporting onto the v6
///   device directory (required before storage 7 can be approved), while gating expensive storage-7-dependent
///   reconciliation and consent checks with bounded re-probe backoff.
public actor AgentOwnerWorkspaceGate {
    public struct ModelReportReceipt: Sendable, Equatable {
        public let bindingId: String
        public let catalogue: [String]
        public let modelIds: [String]
        public let reportedAt: String
        public let reportedAtInstant: ContinuousClock.Instant

        public init(bindingId: String, catalogue: [String], modelIds: [String], reportedAt: String,
                    reportedAtInstant: ContinuousClock.Instant) {
            self.bindingId = bindingId
            self.catalogue = catalogue
            self.modelIds = modelIds
            self.reportedAt = reportedAt
            self.reportedAtInstant = reportedAtInstant
        }
    }

    public struct Config: Sendable, Equatable {
        public var unsupportedBaseBackoff: Duration
        public var unsupportedMaxBackoff: Duration
        public var storage7UnavailableBaseBackoff: Duration
        public var storage7UnavailableMaxBackoff: Duration
        public var modelReportRefreshInterval: Duration

        public init(
            unsupportedBaseBackoff: Duration = .seconds(120),
            unsupportedMaxBackoff: Duration = .seconds(900),
            storage7UnavailableBaseBackoff: Duration = .seconds(120),
            storage7UnavailableMaxBackoff: Duration = .seconds(900),
            modelReportRefreshInterval: Duration = .seconds(600)
        ) {
            self.unsupportedBaseBackoff = unsupportedBaseBackoff
            self.unsupportedMaxBackoff = unsupportedMaxBackoff
            self.storage7UnavailableBaseBackoff = storage7UnavailableBaseBackoff
            self.storage7UnavailableMaxBackoff = storage7UnavailableMaxBackoff
            self.modelReportRefreshInterval = modelReportRefreshInterval
        }
    }

    private struct BackoffState: Sendable {
        var failures: Int = 0
        var until: ContinuousClock.Instant
    }

    private let config: Config
    private let now: @Sendable () -> ContinuousClock.Instant
    private var routinesBackoff: [WorkspaceBoundary: BackoffState] = [:]
    private var storage7Backoff: [WorkspaceBoundary: BackoffState] = [:]
    private var modelReports: [WorkspaceBoundary: ModelReportReceipt] = [:]

    public init(
        config: Config = Config(),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.config = config
        self.now = now
    }

    private static func delay(base: Duration, cap: Duration, failures: Int) -> Duration {
        let shift = min(max(0, failures - 1), 6)
        let multiplier = Int64(1 << shift)
        let candidate = base * multiplier
        return candidate > cap ? cap : candidate
    }

    public static func isRoutinesUnsupported(_ error: Error) -> Bool {
        guard let err = error as? FreshCoreError else { return false }
        return ["standard_workspace_required", "routine_profile_unavailable", "device_request_denied"].contains(err.code)
    }

    public static func isStorage7Unavailable(_ error: Error) -> Bool {
        (error as? FreshCoreError)?.code == "agents_profile_unavailable"
    }

    /// True if the workspace's Routines/device check should be skipped during this cycle due to active backoff.
    public func shouldSkipRoutinesCheck(for boundary: WorkspaceBoundary, force: Bool) -> Bool {
        guard !force, let state = routinesBackoff[boundary] else { return false }
        return now() < state.until
    }

    public func recordRoutinesSuccess(for boundary: WorkspaceBoundary) {
        routinesBackoff[boundary] = nil
    }

    public func recordRoutinesFailure(for boundary: WorkspaceBoundary, error: Error) {
        guard Self.isRoutinesUnsupported(error) else { return }
        let failures = (routinesBackoff[boundary]?.failures ?? 0) + 1
        let wait = Self.delay(base: config.unsupportedBaseBackoff, cap: config.unsupportedMaxBackoff, failures: failures)
        routinesBackoff[boundary] = BackoffState(failures: failures, until: now() + wait)
        modelReports[boundary] = nil
    }

    /// Called when this Mac is not enrolled or has been revoked in `boundary`: clears cached model reports and storage-7 state.
    public func recordNotEnrolledOrRevoked(for boundary: WorkspaceBoundary) {
        modelReports[boundary] = nil
        storage7Backoff[boundary] = nil
    }

    /// Returns a reusable model report receipt when the live device row already reflects our last report for the same
    /// binding and tariff catalogue within the refresh interval. Returns `nil` when a fresh `reportModels` call is needed
    /// (including bootstrap when `device.modelIds == nil`, binding change, catalogue change, or forced refresh).
    public func reusableModelReport(
        for boundary: WorkspaceBoundary,
        device: WorkspaceRoutineDevice,
        catalogue: [String],
        force: Bool
    ) -> ModelReportReceipt? {
        guard !force,
              let receipt = modelReports[boundary],
              receipt.bindingId == device.id,
              receipt.catalogue == catalogue,
              let serverModels = device.modelIds,
              serverModels == receipt.modelIds,
              now() - receipt.reportedAtInstant < config.modelReportRefreshInterval
        else { return nil }
        return receipt
    }

    public func recordModelReport(
        for boundary: WorkspaceBoundary,
        bindingId: String,
        catalogue: [String],
        modelIds: [String],
        reportedAt: String
    ) {
        modelReports[boundary] = ModelReportReceipt(
            bindingId: bindingId,
            catalogue: catalogue,
            modelIds: modelIds,
            reportedAt: reportedAt,
            reportedAtInstant: now()
        )
    }

    /// True if storage-7-dependent work (`syncOffer`, `reconcile`, `consents`) should be skipped during this cycle.
    /// Note: bootstrap model reporting ALWAYS runs before this gate is consulted.
    public func shouldSkipStorage7Work(for boundary: WorkspaceBoundary, force: Bool) -> Bool {
        guard !force, let state = storage7Backoff[boundary] else { return false }
        return now() < state.until
    }

    public func recordStorage7Supported(for boundary: WorkspaceBoundary) {
        storage7Backoff[boundary] = nil
    }

    public func recordStorage7Unavailable(for boundary: WorkspaceBoundary) {
        let failures = (storage7Backoff[boundary]?.failures ?? 0) + 1
        let wait = Self.delay(base: config.storage7UnavailableBaseBackoff, cap: config.storage7UnavailableMaxBackoff, failures: failures)
        storage7Backoff[boundary] = BackoffState(failures: failures, until: now() + wait)
    }

    public func reset(boundary: WorkspaceBoundary) {
        routinesBackoff[boundary] = nil
        storage7Backoff[boundary] = nil
    }

    public func resetWorkspace(workspaceId: String) {
        routinesBackoff = routinesBackoff.filter { $0.key.workspaceId != workspaceId }
        storage7Backoff = storage7Backoff.filter { $0.key.workspaceId != workspaceId }
    }

    public func resetAll() {
        routinesBackoff.removeAll()
        storage7Backoff.removeAll()
        modelReports.removeAll()
    }
}

/// Lazily loads the managed relay model catalogue at most once per owner-session cycle and shares it across workspaces.
public actor AgentOwnerCycleCatalogue {
    private var cached: [String]?
    private let load: @Sendable () async -> [String]

    public init(load: @escaping @Sendable () async -> [String]) {
        self.load = load
    }

    public func models() async -> [String] {
        if let cached { return cached }
        let fetched = await load()
        cached = fetched
        return fetched
    }
}
