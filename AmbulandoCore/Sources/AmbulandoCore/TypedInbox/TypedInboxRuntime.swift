import Foundation

/// Signs only as the boundary's own account. An identity swapped after a workspace was opened can neither sign Inbox requests nor
/// messages for it; the request fails and the queued work stays queued.
struct BoundarySigner: EventSigner {
    let inner: EventSigner
    let signerNpub: String

    func requireOwner() async throws {
        guard NostrKeys.npub(publicKeyHex: try await inner.publicKeyHex()) == signerNpub else { throw FreshCoreError("identity_changed") }
    }
    func sign(_ template: NostrEventTemplate) async throws -> NostrEvent {
        try await requireOwner()
        let event = try await inner.sign(template)
        guard NostrKeys.npub(publicKeyHex: event.pubkey) == signerNpub else { throw FreshCoreError("identity_changed") }
        return event
    }
    func publicKeyHex() async throws -> String { try await inner.publicKeyHex() }
}

/// Everything one typed workspace needs for its Personal Inbox: the sender that drains the shared outbox through the typed engine, the
/// installation gate that remembers an approved profile, and the manager's one explicit approval operation.
public struct TypedInboxRuntime: Sendable {
    public let sender: PersonalInboxSender
    public let installation: TypedInboxInstallation
    public let package: TypedInboxPackage
    let boundary: WorkspaceBoundary
    let transport: HTTPTransport
    let signer: EventSigner

    /// `transport` must already be gated by the workspace's read and write activity (a paused or closed workspace sends nothing).
    public static func make(boundary: WorkspaceBoundary, store: LocalStore, signer: EventSigner, transport: HTTPTransport, engine: SyncEngine,
                            writeActivity: WorkspaceActivity, assignment: @escaping @Sendable () async -> ChiefOfStaffAssignment?,
                            package: TypedInboxPackage? = nil) throws -> TypedInboxRuntime {
        let package = try package ?? TypedInboxPackage.bundled()
        let origin = try TowerOrigin(boundary.origin)
        let pinned = BoundarySigner(inner: signer, signerNpub: boundary.signerNpub)
        let client = TowerClient(origin: origin, transport: transport, signer: pinned)
        let api = TowerAPI(client: client)
        let port = TowerTypedInboxPort(api: api, workspaceId: boundary.workspaceId, appNpub: boundary.appNpub)
        let installation = TypedInboxInstallation(boundary: boundary, store: store, package: package, client: client)
        let space = TypedInboxSpace(port: port, viewerNpub: boundary.signerNpub, owner: package.ownerPermissions, chiefOfStaff: package.chiefOfStaffPermissions)
        let messages = TowerTypedInboxMessages(api: api, workspaceId: boundary.workspaceId, appNpub: boundary.appNpub, viewerNpub: boundary.signerNpub)
        let typed = try TypedPersonalInboxEngine(boundary: boundary, space: space, installation: installation, messages: messages, members: { try await port.members() },
                                                 signer: pinned, store: store, boundaryCheck: { try await pinned.requireOwner() })
        let sender = PersonalInboxSender(engine: engine, inbox: typed, writeActivity: writeActivity, assignment: assignment)
        return TypedInboxRuntime(sender: sender, installation: installation, package: package, boundary: boundary, transport: transport, signer: pinned)
    }

    /// The manager's approval, built only for the confirming tap. It reaches nothing but this workspace's and application's manifest routes.
    public func approval() throws -> TypedInboxApproval {
        TypedInboxApproval(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer, workspaceId: boundary.workspaceId,
                           appNpub: boundary.appNpub, package: package)
    }

    /// What the manager may be offered: the exact reviewed update, or why there is nothing to approve. Read-only.
    public func offer() async throws -> TypedInboxOffer {
        let state = try await installation.refresh()
        switch state {
        case .needsApproval(let profile): return .offer(profile, package.summary(for: profile))
        case .ready: return .nothing("The Inbox update is already approved. Refresh the Inbox.")
        case .notInstalled: return .nothing("This workspace has no Ambulando app data, so there is nothing to approve.")
        case .unsupported(let version, _): return .nothing("This workspace's app data (v\(version)) is not one this app version can extend. Update the app first.")
        case .unavailable(let code): return .nothing("Could not check this workspace right now (\(code)). Try again.")
        }
    }

    /// The manager's explicit approval of exactly `profile`: stage, require Tower to hold exactly the bundled digest, approve that
    /// version, read the installation back and remember the approved profile. Tower refuses anyone without `workspace.manage`.
    @discardableResult
    public func approve(_ profile: TypedInboxPackage.Profile) async throws -> TypedInboxState {
        let approval = try approval()
        let state = try await approval.approve(try await approval.stage(profile))
        try await installation.record(state)
        return state
    }
}

public enum TypedInboxOffer: Sendable, Equatable {
    case offer(TypedInboxPackage.Profile, TypedInboxReviewSummary)
    case nothing(String)
}
