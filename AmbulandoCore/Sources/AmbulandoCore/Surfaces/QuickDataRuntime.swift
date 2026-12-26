import Foundation
import RoutineStorage

public typealias QuickDataBridge = RoutineStorage.QuickDataBridge

extension TypedInboxRuntime {
    public func quickData(file: FileRecord, revision: String, engine: SyncEngine) -> QuickDataBridge {
        QuickDataBridge { operation in
            guard file.workspaceId == boundary.workspaceId, !file.archived else { throw QuickDataBridge.Failure.invalid }
            return try await engine.perform("quick-data-" + UUID().uuidString, priority: .user) {
                let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
                return try await client.withTypedScope {
                    guard try await client.encryptedScope(workspaceId: boundary.workspaceId, appNpub: boundary.appNpub) == nil
                    else { throw QuickDataBridge.Failure.invalid }
                    let store = QuickDataStore(workspace: boundary.workspaceId, app: boundary.appNpub,
                        actorNpub: boundary.signerNpub, channel: file.channelId, file: file.id, revision: revision) { method, path, data in
                        let v5 = path.hasPrefix("/api/v5/")
                        let response = try await client.exchange(method: method, path: path,
                            appNpub: v5 ? nil : boundary.appNpub, jsonBody: data, appDataManifestVersion: v5 ? "11" : nil)
                        if response.status == 409 { throw QuickDataBridge.Failure.conflict }
                        guard (200...299).contains(response.status) else { throw QuickDataBridge.Failure.invalid }
                        return response.body
                    }
                    return try await store.execute(operation)
                }
            }
        }
    }
}
