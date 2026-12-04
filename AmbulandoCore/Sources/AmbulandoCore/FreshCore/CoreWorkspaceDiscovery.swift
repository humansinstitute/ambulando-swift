import Foundation

/// Typed discovery cannot erase a known fresh workspace merely because its app schema needs an update.
enum CoreWorkspaceDiscovery {
    static func needsTypedDiscovery(connection: ConnectionRecord, store: LocalStore) async throws -> Bool {
        let known = try await store.reader.workspaces(connectionId: connection.id)
        if known.isEmpty { return true } // No automatic app/default-mode inference on an existing connection.
        for workspace in known {
            let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
            if try await store.reader.state(CoreWorkspaceMode.key(boundary)) == nil { return true }
        }
        return false
    }
    static func merge(connection: ConnectionRecord, typed: [WorkspaceRecord], store: LocalStore,
                      identity: IdentityService, transport: HTTPTransport) async throws -> [WorkspaceRecord] {
        var result = typed
        let known = try await store.reader.workspaces(connectionId: connection.id)
        for cached in known {
            let boundary = try WorkspaceBoundary(connection: connection, workspace: cached)
            guard let encoded = try await store.reader.state(CoreWorkspaceMode.key(boundary)) else { continue }
            let mode = try JSONDecoder().decode(CoreWorkspaceMode.self, from: Data(encoded.utf8))
            try mode.validate(boundary: boundary)
            guard connection.towerNpub == mode.serviceNpub else { throw FreshCoreError("backend_service_changed") }
            result.removeAll { $0.id == cached.id && $0.appNpub == cached.appNpub }
            guard case .unlocked(let npub) = await identity.state, npub == connection.signerNpub else {
                result.append(cached) // Cached visibility grants no fresh read/write credential.
                continue
            }
            let origin = try TowerOrigin(connection.origin)
            let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: connection.signerNpub, serviceNpub: mode.serviceNpub)
            let backend = try CoreBackendClient(client: TowerClient(origin: origin, transport: transport, signer: identity), boundary: backendBoundary) {
                guard case .unlocked(let current) = await identity.state, current == connection.signerNpub else { return nil }
                return backendBoundary
            }
            do {
                let workspace = try await backend.workspace(cached.id)
                let raw = try CoreJSON.object(["identity": .object(["workspace_id": .string(workspace.id), "app_npub": .string(cached.appNpub), "workspace_owner_npub": .string(workspace.ownerNpub), "workspace_service_npub": .string(workspace.namespaceNpub), "tower_service_npub": .string(workspace.serviceNpub)]),
                    "label": .string(workspace.name), "tower_base_url": .string(connection.origin)]).canonicalData()
                try await backend.requireBoundary()
                result.append(try WorkspaceRecord(raw: raw))
            } catch let error as FreshCoreError where error.status == 404 {
                // Only authoritative neutral workspace denial removes this entry. App status/version is separate.
            }
        }
        return result
    }
}
