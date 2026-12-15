import Foundation

/// What a typed workspace's Inbox may do right now, from its own approved installation. Only a verified `ready` installation is
/// remembered (per full boundary), so queued captures drain offline after a restart but nothing is ever concluded from a failure.
public actor TypedInboxInstallation {
    public static func evidenceKey(_ boundary: WorkspaceBoundary) -> String { "ambulando.typed-inbox:" + boundary.id }

    let boundary: WorkspaceBoundary
    let store: LocalStore
    let package: TypedInboxPackage
    let installer: TypedInboxInstaller
    let client: TowerClient
    private var generation = UUID()

    public init(boundary: WorkspaceBoundary, store: LocalStore, package: TypedInboxPackage, client: TowerClient,
                successors: [TypedInboxInstallBase: TypedInboxInstallBase] = [:]) {
        self.boundary = boundary; self.store = store; self.package = package; self.client = client
        installer = TypedInboxInstaller(client: client, workspaceId: boundary.workspaceId, appNpub: boundary.appNpub, package: package, successors: successors)
    }

    /// The approved profile version remembered for this boundary, only when it is one this build ships.
    public func approvedProfile() async -> Int64? {
        guard let text = try? await store.reader.state(Self.evidenceKey(boundary)), let version = Int64(text),
              package.profiles.contains(where: { $0.version == version }) else { return nil }
        return version
    }

    /// Network failures preserve offline evidence. An explicit incompatible installation
    /// supersedes it, so a previously approved version cannot bypass a hold on restart.
    @discardableResult
    public func refresh() async throws -> TypedInboxState {
        let token = UUID()
        generation = token
        guard client.origin.description == boundary.origin, let signer = client.signer,
              NostrKeys.npub(publicKeyHex: try await signer.publicKeyHex()) == boundary.signerNpub else {
            throw IdentityError.signerMismatch
        }
        let state = try await installer.state()
        guard generation == token else { throw CancellationError() }
        try Task.checkCancellation()
        let key = Self.evidenceKey(boundary)
        switch state {
        case .ready(let version): try await store.writer.setState(key, String(version))
        case .unavailable(let code) where !["inbox_tables_unverified", "unsafe_read_profile", "unsupported_read_profile"].contains(code): break
        default: try await store.writer.setState(key, nil)
        }
        guard generation == token else { throw CancellationError() }
        return state
    }

    /// The Inbox tables with the approved profile, or nil while no approval is remembered.
    public func tables() async -> TypedInboxTables? {
        guard let version = await approvedProfile() else { return nil }
        return TypedInboxTables(client: client, workspaceId: boundary.workspaceId, appNpub: boundary.appNpub, profileVersion: version)
    }

    /// Remembers the state an approval read back (the manager's confirmed update).
    public func record(_ state: TypedInboxState) async throws {
        if case .ready(let version) = state {
            generation = UUID()
            try await store.writer.setState(Self.evidenceKey(boundary), String(version))
        }
    }
}
