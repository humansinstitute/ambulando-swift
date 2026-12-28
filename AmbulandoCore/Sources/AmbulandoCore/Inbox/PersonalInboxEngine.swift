import Foundation

public struct PersonalInboxSyncResult: Sendable, Equatable {
    public let binding: PersonalInboxBinding?
    public let captureCount: Int
    public let proposalCount: Int
    public init(binding: PersonalInboxBinding?, captureCount: Int, proposalCount: Int) {
        self.binding = binding; self.captureCount = captureCount; self.proposalCount = proposalCount
    }
}

public struct PersonalInboxDrainResult: Sendable, Equatable {
    public let flushedCount: Int
    public let remainingCount: Int
    public let lastError: String?
    public init(flushedCount: Int, remainingCount: Int, lastError: String?) {
        self.flushedCount = flushedCount; self.remainingCount = remainingCount; self.lastError = lastError
    }
}

/// What the Inbox sender needs from an engine: one implementation per way a workspace stores the Inbox (core NStack workspace or
/// typed workspace). Both share the local store, the durable outbox and the cards the screen renders.
public protocol PersonalInboxEngine: Sendable {
    var boundary: WorkspaceBoundary { get }
    var store: LocalStore { get }
    var keys: PersonalInboxKeys { get throws }
    /// Throws unless the connection still belongs to the exact account/workspace/application boundary.
    func requireBoundary() async throws

    @discardableResult
    func ensureProvisioned(assignedCosNpub: String?, assignedCosDisplayName: String?, runtimeKind: String?, reconcileUnassigned: Bool) async throws -> PersonalInboxBinding
    @discardableResult
    func assignChiefOfStaff(agentNpub: String?, displayName: String?, runtimeKind: String?) async throws -> PersonalInboxBinding
    @discardableResult
    func syncInbox(assignedCosNpub: String?, assignedCosDisplayName: String?, runtimeKind: String?, provisionIfMissing: Bool, reconcileUnassigned: Bool) async throws -> PersonalInboxSyncResult
    @discardableResult
    func drainOutbox(assignedCosNpub: String?, assignedCosDisplayName: String?, runtimeKind: String?, includeFailed: Bool, onlyCaptureItemId: String?, verify: (@Sendable () async throws -> Void)?) async throws -> PersonalInboxDrainResult
}

extension CorePersonalInboxEngine: PersonalInboxEngine {
    public func requireBoundary() async throws { try await app.requireBoundary() }
}
