import Foundation

/// Signs only as the boundary's own account. An identity swapped after a workspace was opened can neither sign Inbox requests nor
/// messages for it; the request fails and the queued work stays queued.
struct BoundarySigner: EventSigner {
    let inner: EventSigner
    let signerNpub: String
    // NativeDirectTransport wraps the read transport. Keep its engine's lease
    // available even when the concrete WorkspaceHTTPTransport is hidden.
    var activity: WorkspaceActivity? = nil

    func requireOwner() async throws {
        guard NostrKeys.npub(publicKeyHex: try await inner.publicKeyHex()) == signerNpub else { throw FreshCoreError("identity_changed") }
    }
    func sign(_ template: NostrEventTemplate) async throws -> NostrEvent {
        try await requireOwner()
        let event = try await inner.sign(template)
        guard NostrKeys.npub(publicKeyHex: event.pubkey) == signerNpub else { throw FreshCoreError("identity_changed") }
        return event
    }
    func publicKeyHex() async throws -> String {
        let key = try await inner.publicKeyHex()
        guard NostrKeys.npub(publicKeyHex: key) == signerNpub else { throw IdentityError.signerMismatch }
        return key
    }
}

/// Everything one typed workspace needs for its Personal Inbox: the sender that drains the shared outbox through the typed engine, the
/// installation gate that remembers an approved profile, and the manager's one explicit approval operation.
public struct TypedInboxRuntime: Sendable {
    public let sender: PersonalInboxSender
    public let installation: TypedInboxInstallation
    public let package: TypedInboxPackage
    /// The reviewed Chief of Staff tables extension (version 4 over Inbox version 3); nil only if the bundled file could not be verified.
    public let chiefOfStaffPackage: TypedChiefOfStaffPackage?
    let boundary: WorkspaceBoundary
    let transport: HTTPTransport
    let signer: EventSigner

    /// `transport` must already be gated by the workspace's read and write activity (a paused or closed workspace sends nothing).
    public static func make(boundary: WorkspaceBoundary, store: LocalStore, signer: EventSigner, transport: HTTPTransport, engine: SyncEngine,
                            writeActivity: WorkspaceActivity, personalSync: WorkspaceSync? = nil, assignment: @escaping @Sendable () async -> ChiefOfStaffAssignment? = { nil },
                            package: TypedInboxPackage? = nil, chiefOfStaffPackage: TypedChiefOfStaffPackage? = nil) throws -> TypedInboxRuntime {
        let package = try package ?? TypedInboxPackage.bundled()
        // An unverifiable Chief of Staff bundle only turns that extension off: the Inbox and the Files keep working.
        let cos = chiefOfStaffPackage ?? (try? TypedChiefOfStaffPackage.bundled())
        let origin = try TowerOrigin(boundary.origin)
        let pinned = BoundarySigner(inner: signer, signerNpub: boundary.signerNpub, activity: engine.activity)
        let client = TowerClient(origin: origin, transport: transport, signer: pinned)
        let api = TowerAPI(client: client)
        let port = TowerTypedInboxPort(api: api, workspaceId: boundary.workspaceId, appNpub: boundary.appNpub)
        let installation = TypedInboxInstallation(boundary: boundary, store: store, package: package, client: client, successors: cos?.inboxSuccessors ?? [:])
        let space = TypedInboxSpace(port: port, viewerNpub: boundary.signerNpub, owner: package.ownerPermissions, chiefOfStaff: package.chiefOfStaffPermissions)
        let messages = TowerTypedInboxMessages(api: api, workspaceId: boundary.workspaceId, appNpub: boundary.appNpub, viewerNpub: boundary.signerNpub)
        let typed = try TypedPersonalInboxEngine(boundary: boundary, space: space, installation: installation, messages: messages, members: { try await port.members() },
                                                 signer: pinned, store: store, boundaryCheck: { try await pinned.requireOwner() })
        let sender = PersonalInboxSender(engine: engine, inbox: typed, writeActivity: writeActivity, personalSync: personalSync, assignment: assignment)
        return TypedInboxRuntime(sender: sender, installation: installation, package: package, chiefOfStaffPackage: cos, boundary: boundary, transport: transport, signer: pinned)
    }

    public func prepareMemberInbox(recipient: String) async throws {
        guard let inbox = sender.inbox as? TypedPersonalInboxEngine else { throw TowerError.malformed("Inbox") }
        try await inbox.requireBoundary()
        try await inbox.space.prepareMemberInbox(workspace: boundary.workspaceId, recipient: recipient)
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

extension TypedInboxRuntime {
    /// The owner's Chief of Staff approval, built only for the confirming tap. It reaches nothing but this workspace's and application's manifest routes.
    public func chiefOfStaffApproval() throws -> TypedChiefOfStaffApproval {
        guard let chiefOfStaffPackage else { throw FreshCoreError("typed_chief_of_staff_unavailable") }
        return TypedChiefOfStaffApproval(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer, workspaceId: boundary.workspaceId,
                                         appNpub: boundary.appNpub, package: chiefOfStaffPackage)
    }

    /// Reads the live Chief of Staff installation (read-only `capabilities`), or nil when this build has no verified Chief of Staff package.
    public func chiefOfStaffState() async throws -> TypedChiefOfStaffState? {
        guard let chiefOfStaffPackage else { return nil }
        let origin = try TowerOrigin(boundary.origin)
        let client = TowerClient(origin: origin, transport: transport, signer: signer)
        return try await TypedChiefOfStaffInstaller(client: client, workspaceId: boundary.workspaceId, appNpub: boundary.appNpub, package: chiefOfStaffPackage).state()
    }

    /// What the owner may be offered for the Chief of Staff tables: the exact reviewed update, or why there is nothing to approve. Read-only.
    public func chiefOfStaffOffer() async throws -> TypedChiefOfStaffOffer {
        TypedChiefOfStaffOffer.make(state: try await chiefOfStaffState(), package: chiefOfStaffPackage)
    }

    /// The owner's explicit approval of exactly `profile`: stage over Inbox version 3, require Tower to hold exactly the bundled digest, approve
    /// that version and read the installation back. Tower refuses anyone without `workspace.manage`.
    @discardableResult
    public func approveChiefOfStaff(_ profile: TypedChiefOfStaffPackage.Profile) async throws -> TypedChiefOfStaffState {
        let approval = try chiefOfStaffApproval()
        let state = try await approval.approve(try await approval.stage(profile))
        // The Inbox must keep resolving as current over v4; remember that readback too.
        _ = try? await installation.refresh()
        return state
    }
}

public enum TypedChiefOfStaffOffer: Sendable, Equatable {
    case offer(TypedChiefOfStaffPackage.Profile, TypedInboxReviewSummary)
    case nothing(String)

    /// The reviewed update is offered only over exactly Inbox version 3; every other state says why there is nothing to approve.
    public static func make(state: TypedChiefOfStaffState?, package: TypedChiefOfStaffPackage?) -> TypedChiefOfStaffOffer {
        guard let package else { return .nothing("This version of Ambulando cannot verify the topic index update.") }
        switch state {
        case .needsApproval(let profile)?: return .offer(profile, package.summary(for: profile))
        case .ready?: return .nothing("The topic index update is already approved.")
        case .notInstalled?: return .nothing("This workspace has no Ambulando app data, so there is nothing to approve.")
        case .unsupported(let version, _)?:
            return .nothing(version < 3 ? "Approve the Inbox update first; the topic index update builds on it."
                                         : "This workspace's app data (v\(version)) is not one this app version can extend. Update the app first.")
        case .unavailable(let code)?: return .nothing("Could not check this workspace right now (\(code)). Try again.")
        case nil: return .nothing("This version of Ambulando cannot verify the topic index update.")
        }
    }
}

public enum TypedInboxOffer: Sendable, Equatable {
    case offer(TypedInboxPackage.Profile, TypedInboxReviewSummary)
    case nothing(String)
}
