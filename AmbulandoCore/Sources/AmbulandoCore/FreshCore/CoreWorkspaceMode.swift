import Foundation

/// Explicit fresh-mode attachment. Legacy workspaces have no such record and are never converted by discovery.
public struct CoreWorkspaceMode: Codable, Sendable, Equatable {
    public let boundary: WorkspaceBoundary
    public let serviceNpub: String
    public let manifestVersion: Int64
    public let manifestSha256: String
    public init(app: CoreApplicationClient) {
        boundary = app.boundary; serviceNpub = app.backend.boundary.serviceNpub
        manifestVersion = app.schema.version; manifestSha256 = app.schema.sha256
    }
    public static func key(_ boundary: WorkspaceBoundary) -> String { "ambulando.core.workspace-mode.v1:" + boundary.id }
    public func validate(boundary: WorkspaceBoundary) throws {
        guard self.boundary == boundary, manifestVersion > 0, CoreValidation.hash(manifestSha256) else { throw FreshCoreError("stored_application_mode_mismatch") }
        _ = try CoreValidation.npub(serviceNpub)
    }
}
