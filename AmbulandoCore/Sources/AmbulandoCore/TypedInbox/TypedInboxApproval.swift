import Foundation

/// What the workspace manager reads before approving: exactly what the manifest adds, keeps and permits. Built only from the bundled profile.
public struct TypedInboxReviewSummary: Sendable, Equatable {
    public let version: Int64
    public let sha256: String
    public let baseVersion: Int64
    public let baseSha256: String
    public let addedTables: [String]
    public let preservedTables: [String]
    public let verbs: [String: String]
    public let ownerPermissions: [String]
    public let chiefOfStaffPermissions: [String]
}

/// The exact staged manifest the manager is about to approve, already compared (by checksum) with the bundled one.
public struct TypedInboxReview: Sendable, Equatable {
    public let profile: TypedInboxPackage.Profile
    public let alreadyApproved: Bool
}

public struct TypedInboxApprovalError: Error, Equatable, Sendable, LocalizedError {
    public let code: String
    public init(_ code: String) { self.code = code }
    public var errorDescription: String? {
        switch code {
        case "http_404", "http_403", "unavailable": return "Tower did not allow this account to approve the update. Nothing was changed."
        case "staged_manifest_mismatch", "approved_manifest_mismatch": return "The checksum Tower returned is not the one shown here. Nothing was approved."
        case "manifest_conflict", "approval_order_conflict", "http_409": return "The workspace changed while you were reviewing. Review the update again; nothing was approved."
        case "approved_readback_mismatch": return "The update was not confirmed on the workspace, so the Inbox stays off. Your captures are kept."
        default: return "The Inbox update could not be approved (\(code)). Nothing was written to your Inbox."
        }
    }
}

extension TypedInboxPackage {
    public func summary(for profile: Profile) -> TypedInboxReviewSummary {
        let manifestTables = Set(profile.manifest["tables"]?.fields?.keys.map { $0 } ?? [])
        var verbs: [String: String] = [:]
        for (key, value) in profile.manifest["verbs"]?.fields ?? [:] where key.hasPrefix("ambulando.inbox_") {
            if let text = value.text { verbs[key] = text }
        }
        return TypedInboxReviewSummary(
            version: profile.version, sha256: profile.sha256, baseVersion: profile.base.version, baseSha256: profile.base.sha256 ?? "",
            addedTables: tables.sorted(), preservedTables: manifestTables.subtracting(tables).sorted(), verbs: verbs,
            ownerPermissions: ownerPermissions.sorted(), chiefOfStaffPermissions: chiefOfStaffPermissions.sorted())
    }
}

/// The one explicit manager operation that installs the reviewed Inbox manifest on a typed workspace: stage it (idempotent; Tower
/// returns the checksum it holds), compare that checksum with the bundled digest, and only then approve exactly that version. It is
/// the only place a client with a manifest base is built, it can reach nothing but this workspace's and application's manifest and
/// approval routes, and nothing in the app calls it except the manager's own confirmation. Tower enforces `workspace.manage`; a
/// staged version is immutable, so approval cannot bind to content other than the digest shown.
public struct TypedInboxApproval: Sendable {
    let client: TowerClient
    let ordinary: TowerClient
    let base: String
    let workspaceId: String
    let appNpub: String
    let package: TypedInboxPackage

    public init(origin: TowerOrigin, transport: HTTPTransport, signer: EventSigner?, workspaceId: String, appNpub: String, package: TypedInboxPackage) {
        base = "/api/v5/workspaces/\(workspaceId.lowercased())/apps/\(appNpub)"
        client = TowerClient(origin: origin, transport: transport, signer: signer, typedManifestBase: base)
        ordinary = TowerClient(origin: origin, transport: transport, signer: signer)
        self.workspaceId = workspaceId; self.appNpub = appNpub; self.package = package
    }

    static func stageBody(_ profile: TypedInboxPackage.Profile) -> CoreJSON {
        .object(["expected_manifest_version": .integer(profile.base.version), "manifest": profile.manifest])
    }

    public func stage(_ profile: TypedInboxPackage.Profile) async throws -> TypedInboxReview {
        guard package.profiles.contains(where: { $0.version == profile.version && $0.sha256 == profile.sha256 }) else { throw TypedInboxApprovalError("not_bundled_profile") }
        let r = try await client.exchange(method: "PUT", path: "\(base)/manifest", appNpub: nil, jsonBody: try Self.stageBody(profile).canonicalData())
        let o = (try? CoreJSON.parse(r.body)).flatMap { $0.fields == nil ? nil : $0 }
        guard (200...299).contains(r.status) else { throw TypedInboxApprovalError(o?["code"]?.text ?? "http_\(r.status)") }
        guard o?["checksum"]?.text == profile.sha256, versionNumber(o?["manifest_version"]) == profile.version else { throw TypedInboxApprovalError("staged_manifest_mismatch") }
        return TypedInboxReview(profile: profile, alreadyApproved: o?["approved"]?.flag == true)
    }

    private func versionNumber(_ value: CoreJSON?) -> Int64? { value?.number ?? value?.text.flatMap(Int64.init) }

    /// Approves exactly the version `review` proved staged, then reads the installation back.
    public func approve(_ review: TypedInboxReview) async throws -> TypedInboxState {
        if !review.alreadyApproved {
            let body = try CoreJSON.object(["manifest_version": .integer(review.profile.version)]).canonicalData()
            let r = try await client.exchange(method: "POST", path: "\(base)/manifest/approve", appNpub: nil, jsonBody: body)
            let o = (try? CoreJSON.parse(r.body)).flatMap { $0.fields == nil ? nil : $0 }
            guard (200...299).contains(r.status) else { throw TypedInboxApprovalError(o?["code"]?.text ?? "http_\(r.status)") }
            guard o?["checksum"]?.text == review.profile.sha256, o?["approved"]?.flag == true else { throw TypedInboxApprovalError("approved_manifest_mismatch") }
        }
        // Nothing may be written to the Inbox until the installation reads back as exactly the approved profile.
        let state = try await TypedInboxInstaller(client: ordinary, workspaceId: workspaceId, appNpub: appNpub, package: package).state()
        guard state == .ready(profileVersion: review.profile.version) else { throw TypedInboxApprovalError("approved_readback_mismatch") }
        return state
    }
}
