import Foundation

extension WorkspaceSync {
    public func approveFreshAgentEnrollment(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, setup: NStackAgentSetup, review: CoreEnrollmentReview) async throws {
        try await identity.requireSigner(npub: connection.signerNpub)
        guard let services = api(origin: try TowerOrigin(connection.origin)).client.coreServices else { throw FreshCoreError("fresh_operation_unsupported") }
        try services.require(workspace: workspace.id, app: workspace.appNpub)
        _ = try await engine.perform("core-enrollment-approve:" + review.id, priority: .user) { try await CoreAgentEnrollment(services: services).approve(setup, reviewed: review) }
        await refreshAgents(connection, workspace, channelIds: [], force: true)
    }
    public func cancelFreshAgentEnrollment(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, review: CoreEnrollmentReview) async throws {
        guard let services = api(origin: try TowerOrigin(connection.origin)).client.coreServices else { throw FreshCoreError("fresh_operation_unsupported") }
        try services.require(workspace: workspace.id, app: workspace.appNpub)
        try await CoreAgentEnrollment(services: services).cancel(review)
    }
}
