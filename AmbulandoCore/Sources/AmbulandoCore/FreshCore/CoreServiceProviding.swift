import Foundation

struct CoreNativeServices: Sendable { let app: CoreApplicationClient; let store: LocalStore }
protocol CoreServiceProviding: Sendable { var coreServices: CoreNativeServices? { get } }
extension FreshCoreTransport: CoreServiceProviding {
    var coreServices: CoreNativeServices? { .init(app: app, store: store) }
}
extension WorkspaceHTTPTransport: CoreServiceProviding {
    var coreServices: CoreNativeServices? { (base as? any CoreServiceProviding)?.coreServices }
}
extension TowerClient {
    var coreServices: CoreNativeServices? { (transport as? any CoreServiceProviding)?.coreServices }
}

extension CoreNativeServices {
    func require(workspace: String, app: String) throws {
        guard self.app.boundary.workspaceId == workspace, self.app.boundary.appNpub == app else { throw FreshCoreError("native_request_boundary_mismatch") }
    }
    func saveFile(fileId: String, baseVersionId: String, bytes: Data, contentType: String, title: String, summary: String = "") async throws -> CoreJSON {
        let mutation = WorkspaceBoundary.digest([app.boundary.id, "native-file-save", fileId, baseVersionId, SHA256Hex.of(bytes), contentType, title, summary])
        let service = CoreFileService(app: app, store: store)
        if let receipt = try await service.retry(mutationId: mutation) { return receipt }
        let head = try await app.read(table: "files", key: fileId)
        guard let version = head.row["row_version"]?.text else { throw FreshCoreError("invalid_file_head") }
        return try await service.save(fileId: fileId, baseRowVersion: version, baseVersionId: baseVersionId, name: head.row["display_name"]?.text ?? title,
            bytes: bytes, contentType: contentType, mutationId: mutation, versionMetadata: .object(["summary": .string(summary)]))
    }
}
