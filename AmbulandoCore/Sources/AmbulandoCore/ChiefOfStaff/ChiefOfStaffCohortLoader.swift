import Foundation
import Observation

/// The index as shown. `applied`/`index` are derived once, off the main thread, when the rows change; equality is the content revision,
/// so assigning an unchanged index (an update that found nothing new) does not invalidate any view.
public struct ChiefOfStaffReadyCohort: Equatable, Sendable {
    public let channelId: String
    public let assignmentEpoch: Int
    public let jobStatus: ChiefOfStaffJobStatus
    public let ontology: ChiefOfStaffOntology
    public let corrections: ChiefOfStaffCorrections
    public let applied: ChiefOfStaffAppliedOntology
    public let index: ChiefOfStaffTopicIndex
    public let revision: String

    /// The revision a ready result will have once built (nil for any other result).
    static func revisionOf(_ result: CohortLoadResult) -> String? {
        guard case .ready(_, _, _, let job, _, let ontology, _, let corrections, _) = result else { return nil }
        return [job, ontology, corrections].joined(separator: "|")
    }

    public static func == (lhs: ChiefOfStaffReadyCohort, rhs: ChiefOfStaffReadyCohort) -> Bool { lhs.revision == rhs.revision && lhs.channelId == rhs.channelId }

    /// Replays the corrections and builds the lookups on a background thread.
    public static func build(channelId: String, epoch: Int, jobStatus: ChiefOfStaffJobStatus, ontology: ChiefOfStaffOntology,
                             corrections: ChiefOfStaffCorrections, revision: String) async -> ChiefOfStaffReadyCohort {
        await Task.detached(priority: .userInitiated) {
            let applied = ontology.applyingCorrections(corrections.corrections)
            return ChiefOfStaffReadyCohort(channelId: channelId, assignmentEpoch: epoch, jobStatus: jobStatus, ontology: ontology, corrections: corrections,
                                           applied: applied, index: ChiefOfStaffTopicIndex(applied: applied), revision: revision)
        }.value
    }
}

public enum ChiefOfStaffCohortState: Equatable, Sendable {
    case idle
    case loading
    case restricted
    case pendingSetup(assignmentEpoch: Int)
    /// The topic index tables cannot be shown (not installed, needs approval, not active, unconfirmable). Never a Files fallback.
    case indexUnavailable(CohortIndexUnavailable)
    case ready(ChiefOfStaffReadyCohort)
    case error(String)
}

/// Whether the index on screen is being brought up to date. Never replaces the index: a slow or failed update leaves it as it was.
public enum ChiefOfStaffFreshness: Equatable, Sendable {
    case idle
    case updating
    case failed(String)
}

/// Where an index comes from: this device (no request) and the tables (a delta read that reports partial results as it goes).
public struct ChiefOfStaffCohortSource: Sendable {
    public var cached: @Sendable () async -> CohortLoadResult?
    public var read: @Sendable (_ progress: @escaping @Sendable (CohortLoadResult) -> Void) async throws -> CohortLoadResult
    public init(cached: @escaping @Sendable () async -> CohortLoadResult?,
                read: @escaping @Sendable (_ progress: @escaping @Sendable (CohortLoadResult) -> Void) async throws -> CohortLoadResult) {
        self.cached = cached; self.read = read
    }
}

/// The state of one cohort's topic index and how it is kept current.
///
/// Rules: the index stored on this device is the starting state and is applied before any request; an update adds to it and never blanks,
/// replaces or restarts it; an unchanged result assigns nothing; a transient failure keeps the index and says so; only a definite answer
/// (restricted, setup pending, not installed or active) replaces it. A spinner exists only when there is nothing at all to show.
@MainActor @Observable
public final class ChiefOfStaffCohortLoader {
    public var state: ChiefOfStaffCohortState = .idle
    public var freshness: ChiefOfStaffFreshness = .idle
    @ObservationIgnored private var run = 0

    public init() {}

    public func reset() { run += 1; state = .idle; freshness = .idle }

    /// Shows `result` if it is a ready index of a revision other than the one on screen. Returns whether the screen changed.
    @discardableResult
    func apply(_ result: CohortLoadResult, run expected: Int, isCurrent: @MainActor () -> Bool) async -> Bool {
        guard case .ready(let channel, let epoch, let jobStatus, let jobStatusVersion, let ontology, let ontologyVersion, let corrections, let correctionsVersion, _) = result else { return false }
        let revision = [jobStatusVersion, ontologyVersion, correctionsVersion].joined(separator: "|")  // == revisionOf(result)
        if case .ready(let current) = state, current.revision == revision, current.channelId == channel.id { return false }
        let built = await ChiefOfStaffReadyCohort.build(channelId: channel.id, epoch: epoch, jobStatus: jobStatus, ontology: ontology, corrections: corrections, revision: revision)
        guard isCurrent(), expected == run else { return false }
        state = .ready(built)
        return true
    }

    /// Rebuilds the index shown after a correction was saved (replay and lookups off the main thread).
    public func replaceCorrections(_ updated: ChiefOfStaffCorrections, isCurrent: @MainActor () -> Bool) async -> Bool {
        guard case .ready(let existing) = state else { return false }
        let rebuilt = await ChiefOfStaffReadyCohort.build(channelId: existing.channelId, epoch: existing.assignmentEpoch, jobStatus: existing.jobStatus,
                                                          ontology: existing.ontology, corrections: updated, revision: existing.revision + "+" + UUID().uuidString)
        guard isCurrent() else { return false }
        state = .ready(rebuilt)
        return true
    }

    /// Opens and updates the index. `describe` turns an error into the text shown to the person.
    public func load(source: ChiefOfStaffCohortSource, epoch: Int, isCurrent: @MainActor @escaping () -> Bool, describe: (Error) -> String) async {
        run += 1
        let mine = run
        if case .ready = state {} else if let cached = await source.cached() {
            guard isCurrent(), mine == run else { return }
            await apply(cached, run: mine, isCurrent: isCurrent)
        }
        guard isCurrent(), mine == run else { return }
        let hadIndex: Bool
        if case .ready = state { hadIndex = true } else { hadIndex = false; state = .loading }
        freshness = .updating
        let finished = Flag()
        do {
            let result = try await source.read { [weak self] partial in
                // A first load shows its topics while evidence is still arriving.
                Task { @MainActor in
                    guard let self, !finished.isSet else { return }
                    await self.apply(partial, run: mine, isCurrent: isCurrent)
                }
            }
            finished.set()
            guard isCurrent(), mine == run else { return }
            switch result {
            case .restricted:
                state = .restricted
            case .pendingSetup(let epoch):
                state = .pendingSetup(assignmentEpoch: epoch)
            case .indexUnavailable(let why):
                // A transient failure (the network, the server) keeps the index on screen; a definite state (not installed, not active, …) replaces it.
                if hadIndex, case .unavailable = why, case .ready = state {
                    freshness = .failed(why.title)
                    return
                }
                state = .indexUnavailable(why)
            case .ready:
                await apply(result, run: mine, isCurrent: isCurrent)
            }
            freshness = .idle
        } catch is CancellationError {
            finished.set()
            if mine == run { freshness = .idle }
        } catch {
            finished.set()
            guard isCurrent(), mine == run else { return }
            if case .restricted = error as? ChiefOfStaffError {
                state = .restricted
                freshness = .idle
            } else if case .ready = state {
                freshness = .failed(describe(error))
            } else {
                state = .error(describe(error))
                freshness = .idle
            }
        }
    }

    /// Set once the final answer of a read is in, so a late partial cannot replace it.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock(); private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }
}
