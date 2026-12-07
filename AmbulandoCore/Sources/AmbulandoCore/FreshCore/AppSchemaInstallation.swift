import Foundation

public struct CoreInstallationStatus: Codable, Sendable, Equatable {
    public let version: Int64
    public let sha256: String?
    public var installed: Bool { version > 0 }
}

/// Immutable owner review, including the exact retry body. Decoded state is validated before use.
public struct CoreInstallationReview: Codable, Sendable, Equatable {
    public let boundary: WorkspaceBoundary
    public let serviceNpub: String
    public let manifest: CoreJSON
    public let sha256: String
    public let version: Int64
    public let expected: CoreInstallationStatus
    public let changes: CoreJSON
    public let approvalBody: Data
    public var approvalSha256: String { SHA256Hex.of(approvalBody) }

    func validate(boundary: WorkspaceBoundary, service: String) throws {
        guard self.boundary == boundary, serviceNpub == service, manifest["version"]?.number == version,
              expected.version >= 0, expected.version < 9_007_199_254_740_991, version == expected.version + 1,
              expected.version == 0 ? expected.sha256 == nil : CoreValidation.hash(expected.sha256 ?? ""),
              CoreValidation.hash(sha256), SHA256Hex.of(try manifest.manifestCanonicalData()) == sha256,
              approvalBody == (try Self.body(manifest, sha256, expected)) else { throw FreshCoreError("invalid_installation_review") }
    }
    static func body(_ manifest: CoreJSON, _ hash: String, _ expected: CoreInstallationStatus) throws -> Data {
        try CoreJSON.object(["manifest": manifest, "manifest_sha256": .string(hash), "expected_version": .integer(expected.version),
                             "expected_sha256": expected.sha256.map(CoreJSON.string) ?? .null]).canonicalData()
    }
}

public struct CoreInstallationClient: Sendable {
    public let backend: CoreBackendClient
    public let boundary: WorkspaceBoundary
    let current: @Sendable () async -> WorkspaceBoundary?
    var base: String { "/api/v5/workspaces/\(boundary.workspaceId)/apps/\(boundary.appNpub)/installation" }
    public init(backend: CoreBackendClient, boundary: WorkspaceBoundary,
                currentBoundary: @escaping @Sendable () async -> WorkspaceBoundary?) throws {
        guard boundary.origin == backend.boundary.origin, boundary.signerNpub == backend.boundary.signerNpub else { throw FreshCoreError("installation_boundary_mismatch") }
        _ = try CoreValidation.uuid(boundary.workspaceId); _ = try CoreValidation.npub(boundary.appNpub)
        self.backend = try backend.scoped(to: boundary, currentWorkspace: currentBoundary); self.boundary = boundary; current = currentBoundary
    }
    func requireBoundary() async throws {
        try await backend.requireBoundary()
        guard await current() == boundary else { throw FreshCoreError("installation_boundary_changed") }
    }
    private func send(_ method: String, suffix: String = "", body: Data? = nil) async throws -> CoreJSON {
        try await requireBoundary()
        let response = try await backend.send(method: method, path: base + suffix, rawBody: body)
        try await requireBoundary()
        return response
    }
    private func responseBoundary(_ value: CoreJSON) throws {
        guard value["workspace_id"]?.text == boundary.workspaceId, value["app_npub"]?.text == boundary.appNpub else { throw FreshCoreError("installation_response_boundary_mismatch") }
    }
    public func status() async throws -> CoreInstallationStatus {
        let value = try await send("GET"); try responseBoundary(value)
        guard let installed = value["installed"]?.flag, let version = value["manifest_version"]?.number,
              installed ? version > 0 && CoreValidation.hash(value["manifest_sha256"]?.text ?? "") : version == 0 && value["manifest_sha256"] == .null else { throw FreshCoreError("malformed_installation_status") }
        return CoreInstallationStatus(version: version, sha256: value["manifest_sha256"]?.text)
    }
    public func preview(manifest: CoreJSON, sha256: String) async throws -> CoreInstallationReview {
        let bytes = try manifest.manifestCanonicalData()
        guard bytes.count <= 900_000, SHA256Hex.of(bytes) == sha256, let version = manifest["version"]?.number, version > 0 else { throw FreshCoreError("manifest_digest_mismatch") }
        let value = try await send("POST", suffix: "/preview", body: CoreJSON.object(["manifest": manifest]).canonicalData())
        try responseBoundary(value)
        guard value["manifest"] == manifest, value["manifest_sha256"]?.text == sha256,
              let previous = value["expected_version"]?.number, let changes = value["changes"], changes.values != nil else { throw FreshCoreError("installation_preview_mismatch") }
        let expected = CoreInstallationStatus(version: previous, sha256: value["expected_sha256"]?.text)
        let review = CoreInstallationReview(boundary: boundary, serviceNpub: backend.boundary.serviceNpub, manifest: manifest, sha256: sha256,
                                            version: version, expected: expected, changes: changes, approvalBody: try CoreInstallationReview.body(manifest, sha256, expected))
        try review.validate(boundary: boundary, service: backend.boundary.serviceNpub)
        return review
    }
    public func approve(_ review: CoreInstallationReview) async throws {
        try review.validate(boundary: boundary, service: backend.boundary.serviceNpub)
        let value = try await send("POST", body: review.approvalBody)
        guard value["approved"]?.flag == true, value["manifest_version"]?.number == review.version, value["checksum"]?.text == review.sha256 else { throw FreshCoreError("approval_not_confirmed") }
    }
}

public struct CoreInstallationState: Codable, Sendable, Equatable {
    public enum Phase: String, Codable, Sendable { case review, submitted, held, installed }
    public let phase: Phase
    public let review: CoreInstallationReview
}

/// CAS persists the exact state read. Implementations must serialize independent controllers as well as one actor.
public protocol CoreInstallationStore: Sendable {
    func load(boundary: WorkspaceBoundary) async throws -> Data?
    func compareAndSet(boundary: WorkspaceBoundary, expected: Data?, replacement: Data?) async throws -> Bool
}

/// Restore/cancel/render never signs. An unknown outcome remains submitted across restart and requires explicit retry.
public actor CoreInstallationController {
    let api: CoreInstallationClient
    let store: CoreInstallationStore
    var saved: Data?
    var loaded = false
    var state: CoreInstallationState?
    // Actor reentrancy is fenced across storage/network suspension.
    var busy = false
    public init(api: CoreInstallationClient, store: CoreInstallationStore) { self.api = api; self.store = store }
    private func enter() throws { guard !busy else { throw FreshCoreError("installation_operation_in_progress") }; busy = true }
    private func load() async throws {
        try await api.requireBoundary()
        if loaded { return }
        let bytes = try await store.load(boundary: api.boundary)
        try await api.requireBoundary()
        if let bytes {
            guard bytes.count <= 4_000_000 else { throw FreshCoreError("invalid_installation_state") }
            let decoded = try JSONDecoder().decode(CoreInstallationState.self, from: bytes)
            try decoded.review.validate(boundary: api.boundary, service: api.backend.boundary.serviceNpub)
            state = decoded
        }
        saved = bytes; loaded = true
    }
    private func persist(_ next: CoreInstallationState?) async throws {
        try await api.requireBoundary()
        let bytes = try next.map { try JSONEncoder().encode($0) }
        guard try await store.compareAndSet(boundary: api.boundary, expected: saved, replacement: bytes) else { throw FreshCoreError("installation_state_conflict") }
        saved = bytes; state = next
        try await api.requireBoundary()
    }
    public func restore() async throws -> CoreInstallationState? {
        try enter(); defer { busy = false }; try await load(); return state
    }
    /// `expectedBase` is the exact installed state the selected profile was resolved for; a preview over any other base is
    /// never saved, so the owner can only approve the profile chosen for what is actually installed.
    public func prepare(manifest: CoreJSON, sha256: String, expectedBase: CoreInstallBase? = nil) async throws -> CoreInstallationReview {
        try enter(); defer { busy = false }; try await load()
        guard state?.phase != .submitted else { throw FreshCoreError("approval_pending") }
        guard state?.phase != .held else { throw FreshCoreError("approval_requires_new_review") }
        let review = try await api.preview(manifest: manifest, sha256: sha256)
        if let expectedBase {
            guard review.expected.version == expectedBase.version, review.expected.sha256 == expectedBase.sha256 else {
                throw FreshCoreError("installation_base_changed", status: 409)
            }
        }
        try await persist(.init(phase: .review, review: review)); return review
    }
    public func approve(reviewedApprovalSha256 hash: String) async throws {
        try enter(); defer { busy = false }; try await load()
        guard let state, state.review.approvalSha256 == hash else { throw FreshCoreError("review_changed") }
        guard state.phase == .review else { throw FreshCoreError("explicit_retry_required") }
        try await persist(.init(phase: .submitted, review: state.review))
        try await submit(state.review)
    }
    public func retry(reviewedApprovalSha256 hash: String) async throws {
        try enter(); defer { busy = false }; try await load()
        guard let state, state.review.approvalSha256 == hash else { throw FreshCoreError("review_changed") }
        guard state.phase == .submitted else { throw FreshCoreError("no_pending_approval") }
        try await submit(state.review)
    }
    private func submit(_ review: CoreInstallationReview) async throws {
        do { try await api.approve(review); try await persist(.init(phase: .installed, review: review)) }
        catch let error as FreshCoreError {
            if error.status == 409 { try await persist(.init(phase: .held, review: review)) }
            throw error
        }
    }
    public func cancel() async throws {
        try enter(); defer { busy = false }; try await load()
        guard state?.phase != .submitted else { throw FreshCoreError("approval_pending") }
        try await persist(nil)
    }
    public func reconcile() async throws -> CoreInstallationStatus {
        try enter(); defer { busy = false }; try await load()
        guard let state else { throw FreshCoreError("no_pending_approval") }
        let status = try await api.status()
        if status.version == state.review.version && status.sha256 == state.review.sha256 { try await persist(.init(phase: .installed, review: state.review)) }
        else if status.version > state.review.expected.version || status.version == state.review.expected.version && status.sha256 != state.review.expected.sha256 { try await persist(.init(phase: .held, review: state.review)) }
        return status
    }
}
