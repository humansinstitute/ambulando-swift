import Foundation

/// App-neutral connection setup; selection and approval are explicit calls, never side effects of rendering/restoring.
public actor CoreConnectionFlow {
    public let backend: CoreBackendClient
    public let schema: CoreApplicationSchema
    let catalog: LocalStore
    var selected: WorkspaceBoundary?
    var selectionRevision: UInt64 = 0
    var controllers: [String: CoreInstallationController] = [:]
    var busy = false
    public init(backend: CoreBackendClient, schema: CoreApplicationSchema, catalog: LocalStore) {
        self.backend = backend; self.schema = schema; self.catalog = catalog
    }
    public func workspaces() async throws -> [CoreWorkspace] { try await backend.workspaces() }
    public func selectedBoundary() -> WorkspaceBoundary? { selected }
    public func select(_ workspaceId: String) async throws -> CoreInstallationStatus {
        selectionRevision &+= 1
        let revision = selectionRevision
        selected = nil
        let workspace = try await backend.workspace(workspaceId)
        guard revision == selectionRevision else { throw FreshCoreError("workspace_selection_changed") }
        let connection = ConnectionRecord(origin: try TowerOrigin(backend.boundary.origin), signerNpub: backend.boundary.signerNpub, towerNpub: backend.boundary.serviceNpub)
        let record = WorkspaceRecord(id: workspace.id, appNpub: schema.appNpub, label: workspace.name, slug: nil, towerBaseURL: backend.boundary.origin,
                                     role: workspace.ownerNpub == backend.boundary.signerNpub ? "owner" : "member", ownerNpub: workspace.ownerNpub, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: record)
        selected = boundary
        return try await installationClient(boundary).status()
    }
    /// Status of any listed workspace without selecting it, so the chooser can show readiness without
    /// disturbing the current selection or any review in progress.
    public func installationStatus(_ workspaceId: String) async throws -> CoreInstallationStatus {
        let workspace = try await backend.workspace(workspaceId)
        let connection = ConnectionRecord(origin: try TowerOrigin(backend.boundary.origin), signerNpub: backend.boundary.signerNpub, towerNpub: backend.boundary.serviceNpub)
        let record = WorkspaceRecord(id: workspace.id, appNpub: schema.appNpub, label: workspace.name, slug: nil, towerBaseURL: backend.boundary.origin,
                                     role: workspace.ownerNpub == backend.boundary.signerNpub ? "owner" : "member", ownerNpub: workspace.ownerNpub, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: record)
        return try await CoreInstallationClient(backend: backend, boundary: boundary) { boundary }.status()
    }
    private func installationClient(_ boundary: WorkspaceBoundary) throws -> CoreInstallationClient {
        try CoreInstallationClient(backend: backend, boundary: boundary) { [weak self] in await self?.selectedBoundary() }
    }
    private func controller() throws -> CoreInstallationController {
        guard let boundary = selected else { throw FreshCoreError("choose_workspace") }
        if let existing = controllers[boundary.id] { return existing }
        let controller = CoreInstallationController(api: try installationClient(boundary), store: SQLiteCoreInstallationStore(store: catalog))
        controllers[boundary.id] = controller; return controller
    }
    public func restoreReview() async throws -> CoreInstallationState? { try await controller().restore() }
    /// Prepares the declared profile for the selected workspace's exact installed state (fresh install, or the next free
    /// version over a released base). An installed, newer or unknown state is never offered for approval.
    public func review() async throws -> CoreInstallationReview {
        guard let boundary = selected else { throw FreshCoreError("choose_workspace") }
        _ = try await backend.capabilities(workspaceId: boundary.workspaceId, requiring: schema.requiredFeatures)
        switch schema.resolve(try await installationClient(boundary).status()) {
        case .install(let target, let base): return try await controller().prepare(manifest: target.manifest, sha256: target.sha256, expectedBase: base)
        case .current: throw FreshCoreError("application_already_installed")
        case .unsupported(let newer): throw FreshCoreError(newer ? "application_newer_installed" : "application_upgrade_unavailable")
        }
    }
    public func approve(reviewedApprovalSha256: String) async throws { try await controller().approve(reviewedApprovalSha256: reviewedApprovalSha256) }
    public func retry(reviewedApprovalSha256: String) async throws { try await controller().retry(reviewedApprovalSha256: reviewedApprovalSha256) }
    public func reconcile() async throws -> CoreInstallationStatus { try await controller().reconcile() }
    public func cancelReview() async throws { try await controller().cancel() }
    private var createKey: String { "ambulando.core.create.v1:" + WorkspaceBoundary.digest([backend.boundary.origin, backend.boundary.signerNpub, backend.boundary.serviceNpub]) }
    public func pendingCreate() async throws -> CoreWorkspaceCreateIntent? {
        try await backend.requireBoundary()
        guard let text = try await catalog.reader.state(createKey) else { return nil }
        let intent = try JSONDecoder().decode(CoreWorkspaceCreateIntent.self, from: Data(text.utf8))
        guard intent.boundary == backend.boundary else { throw FreshCoreError("stored_create_boundary_mismatch") }
        return intent
    }
    public func create(name: String, description: String = "") async throws -> CoreWorkspace {
        guard !busy else { throw FreshCoreError("connection_operation_in_progress") }; busy = true; defer { busy = false }
        guard try await pendingCreate() == nil else { throw FreshCoreError("workspace_create_pending") }
        let intent = try CoreWorkspaceCreateIntent(boundary: backend.boundary, name: name, description: description)
        let encoded = String(decoding: try JSONEncoder().encode(intent), as: UTF8.self)
        try await backend.requireBoundary()
        guard try await catalog.writer.compareAndSetCoreState(createKey, expected: nil, replacement: encoded) else { throw FreshCoreError("workspace_create_pending") }
        return try await submit(intent, encoded: encoded)
    }
    public func retryCreate() async throws -> CoreWorkspace {
        guard !busy else { throw FreshCoreError("connection_operation_in_progress") }; busy = true; defer { busy = false }
        guard let text = try await catalog.reader.state(createKey), let intent = try await pendingCreate() else { throw FreshCoreError("no_pending_workspace") }
        return try await submit(intent, encoded: text)
    }
    private func submit(_ intent: CoreWorkspaceCreateIntent, encoded: String) async throws -> CoreWorkspace {
        let workspace = try await backend.createWorkspace(intent)
        try await backend.requireBoundary()
        guard try await catalog.writer.compareAndSetCoreState(createKey, expected: encoded, replacement: nil) else { throw FreshCoreError("workspace_create_state_conflict") }
        return workspace
    }
}
