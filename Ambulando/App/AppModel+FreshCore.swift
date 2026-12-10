import AmbulandoCore
import Foundation

extension AppModel {
    func cancelFreshCoreConnection() { freshCoreConnectionEpoch += 1 }
    /// Instance imports never probe legacy descriptors or persist before explicit workspace/schema approval.
    func instanceCoreConnection(_ envelope: String, mode: String) async throws -> CoreConnectionFlow {
        guard isUnlocked, let account = identity.npub, let sync = signingSync, let catalog = catalogStore ?? store else { throw IdentityError.locked }
        freshCoreConnectionEpoch += 1
        let epoch = freshCoreConnectionEpoch
        let locator = try await Task.detached { try InstanceConnection.parse(envelope) }.value
        let selectedOrigin = try locator.origin(mode: mode)
        let pinned = try await catalog.reader.connections().filter { $0.origin == selectedOrigin.description }
        guard !pinned.contains(where: { $0.towerNpub != nil && $0.towerNpub != locator.service_npub }) else { throw AddWorkspaceError.serverIdentityDiffers(AddWorkspaceCopy.serverName(origin: selectedOrigin.description)) }
        guard isUnlocked, identity.npub == account, freshCoreConnectionEpoch == epoch else { throw IdentityError.locked }
        #if os(macOS) || os(iOS)
        fipsTransport.approve(selectedOrigin)
        #endif
        _ = try await locator.prove(mode: mode, transport: sync.transport)
        guard isUnlocked, identity.npub == account, freshCoreConnectionEpoch == epoch else { throw IdentityError.locked }
        let boundary = try CoreBackendBoundary(origin: selectedOrigin, signerNpub: account, serviceNpub: locator.service_npub)
        let client = TowerClient(origin: selectedOrigin, transport: sync.transport, signer: sync.identity)
        let backend = try CoreBackendClient(client: client, boundary: boundary) { [weak self] in
            await MainActor.run {
                guard let self, self.isUnlocked, self.identity.npub == account, self.freshCoreConnectionEpoch == epoch else { return nil }
                return boundary
            }
        }
        return CoreConnectionFlow(backend: backend, schema: try await CoreApplicationSchema.loadBundled(), catalog: catalog)
    }
    /// Uses the same supported native HTTPS/FIPS transport and unlocked signer as existing connections.
    func freshCoreConnection(origin: String) async throws -> CoreConnectionFlow {
        guard isUnlocked, let account = identity.npub, let sync = signingSync, let catalog = catalogStore ?? store else { throw IdentityError.locked }
        freshCoreConnectionEpoch += 1
        let epoch = freshCoreConnectionEpoch
        let descriptor = try await checkDescriptor(origin)
        guard let service = descriptor.stack?.tower_npub, NostrKeys.isValidNpub(service), isUnlocked, identity.npub == account else { throw TowerError.descriptor("backend identity is unavailable") }
        let selectedOrigin = try TowerOrigin(origin)
        let boundary = try CoreBackendBoundary(origin: selectedOrigin, signerNpub: account, serviceNpub: service)
        // WorkspaceSync's original transport preserves FIPS consent and connection health, with no app adapter recursion.
        let client = TowerClient(origin: selectedOrigin, transport: sync.transport, signer: sync.identity)
        let backend = try CoreBackendClient(client: client, boundary: boundary) { [weak self] in
            await MainActor.run {
                guard let self, self.isUnlocked, self.identity.npub == account, self.freshCoreConnectionEpoch == epoch else { return nil }
                return boundary
            }
        }
        return CoreConnectionFlow(backend: backend, schema: try await CoreApplicationSchema.loadBundled(), catalog: catalog)
    }
}
