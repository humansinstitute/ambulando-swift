import Foundation
import Observation

/// The pending composer send of each conversation in one store. Every composer of that conversation (another window,
/// or one recreated by navigating away and back) sees the same send, can cancel it, and cannot start a second copy.
///
/// A send has one commit point: after its press-time draft save is durable, the gate admits it only if it is still
/// pending, not cancelled and still allowed. Cancel succeeds only before that point, so "Nothing will be sent" is true.
@MainActor
@Observable
public final class ComposerSendGate {
    public enum Phase: Sendable, Equatable {
        /// Captured; preparation or the press-time draft save is still running. Cancel is possible.
        case pending
        /// Cancelled before the commit point: this send will not be queued.
        case cancelled
        /// Past the commit point: the message is being written to the outbox. Cancel is no longer possible.
        case committing
    }

    public struct Entry: Sendable, Equatable {
        public let id: UUID
        public internal(set) var phase: Phase
    }

    public enum Outcome: Sendable {
        case queued(OutboxItem?)
        case cancelled
        /// No longer allowed at the commit point (for example the workspace was locked); the reason is shown.
        case refused(String)
        /// The press-time text could not be saved as the durable draft, so there is no revision to fence the enqueue.
        case unsaved
        case failed(any Error)
    }

    private var entries: [String: Entry] = [:]

    public nonisolated init() {}

    public func entry(_ target: ChatTarget) -> Entry? { entries[target.draftKey] }

    /// Starts a send for the conversation, or nil while another send of it is pending.
    public func begin(_ target: ChatTarget) -> UUID? {
        guard entries[target.draftKey] == nil else { return nil }
        let id = UUID()
        entries[target.draftKey] = Entry(id: id, phase: .pending)
        return id
    }

    /// True when the pending send was stopped before its commit point.
    @discardableResult
    public func cancel(_ target: ChatTarget) -> Bool {
        guard entries[target.draftKey]?.phase == .pending else { return entries[target.draftKey]?.phase == .cancelled }
        entries[target.draftKey]?.phase = .cancelled
        return true
    }

    public func isCancelled(_ id: UUID, _ target: ChatTarget) -> Bool {
        guard let entry = entries[target.draftKey], entry.id == id else { return true }
        return entry.phase == .cancelled
    }

    /// Ends a send that will not be queued, or one that has been.
    public func end(_ id: UUID, _ target: ChatTarget) {
        if entries[target.draftKey]?.id == id { entries[target.draftKey] = nil }
    }

    func commit(_ id: UUID, _ target: ChatTarget) -> Bool {
        guard entries[target.draftKey]?.id == id, entries[target.draftKey]?.phase == .pending else { return false }
        entries[target.draftKey]?.phase = .committing
        return true
    }

    /// Waits for the press-time draft save, then commits and enqueues. `admit` is checked at the commit point (after
    /// every local wait), returning the reason the send may no longer be queued. The entry always ends here.
    public func finish(_ id: UUID, _ target: ChatTarget, saved: Task<Int64?, Never>,
                       admit: @MainActor () -> String?,
                       enqueue: @Sendable (Int64) async throws -> OutboxItem?) async -> Outcome {
        defer { end(id, target) }
        let revision = await saved.value
        guard !isCancelled(id, target) else { return .cancelled }
        if let reason = admit() { return .refused(reason) }
        guard let revision else { return .unsaved }
        guard commit(id, target) else { return .cancelled }
        do { return .queued(try await enqueue(revision)) }
        catch { return .failed(error) }
    }
}
