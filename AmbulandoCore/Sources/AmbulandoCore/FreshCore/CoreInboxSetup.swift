import Foundation

extension WorkspaceSync {
    /// Explicit recipient action. This starts future inbox activity and grants no agent any permission.
    public func initializeFreshInbox(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord) async throws {
        try await identity.requireSigner(npub: connection.signerNpub)
        let client = try api(origin: TowerOrigin(connection.origin)).client
        guard let services = client.coreServices else { throw FreshCoreError("fresh_operation_unsupported") }
        try services.require(workspace: workspace.id, app: workspace.appNpub)
        try await engine.perform("core-inbox-start", priority: .user) { try await CoreNotifications(services: services).initialize() }
        let sync = self
        try await engine.perform(Self.notificationsKey(workspace.id), priority: .user) { try await sync.runNotifications(connection, workspace, force: true) }
    }
}
