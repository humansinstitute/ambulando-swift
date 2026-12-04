import AmbulandoCore
import Foundation

extension AppModel {
    func cancelFreshCoreConnection() { freshCoreConnectionEpoch += 1 }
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
