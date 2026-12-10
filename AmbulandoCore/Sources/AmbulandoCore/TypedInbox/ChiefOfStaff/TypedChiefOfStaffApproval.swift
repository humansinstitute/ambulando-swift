import Foundation

public struct TypedChiefOfStaffApprovalError: Error, Equatable, Sendable, LocalizedError {
    public let code: String
    public init(_ code: String) { self.code = code }
    public var errorDescription: String? {
        switch code {
        case "http_404", "http_403", "unavailable": return "Tower did not allow this account to approve the update. Nothing was changed."
        case "staged_manifest_mismatch", "approved_manifest_mismatch": return "The checksum Tower returned is not the one shown here. Nothing was approved."
        case "manifest_conflict", "approval_order_conflict", "http_409": return "The workspace changed while you were reviewing. Review the update again; nothing was approved."
        case "approved_readback_mismatch": return "The update was not confirmed on the workspace, so the topic index stays unavailable until it is approved. Nothing else changed."
        default: return "The Chief of Staff update could not be approved (\(code)). Nothing was changed."
        }
    }
}

extension TypedChiefOfStaffPackage {
    /// What the owner reads before approving: exactly what the manifest adds, keeps and permits. Built only from the bundled profile.
    public func summary(for profile: Profile) -> TypedInboxReviewSummary {
        let manifestTables = Set(profile.manifest["tables"]?.fields?.keys.map { $0 } ?? [])
        var verbs: [String: String] = [:]
        for (key, value) in profile.manifest["verbs"]?.fields ?? [:] where key.hasPrefix("ambulando.cos_") {
            if let text = value.text { verbs[key] = text }
        }
        return TypedInboxReviewSummary(
            version: profile.version, sha256: profile.sha256, baseVersion: profile.base.version, baseSha256: profile.base.sha256 ?? "",
            addedTables: tables.sorted(), preservedTables: manifestTables.subtracting(tables).sorted(), verbs: verbs,
            ownerPermissions: ownerPermissions.sorted(), chiefOfStaffPermissions: chiefOfStaffPermissions.sorted())
    }
}

/// The one explicit owner operation that installs the reviewed Chief of Staff manifest on a typed workspace, exactly like the Inbox
/// approval: stage it (idempotent; Tower returns the checksum it holds), compare that checksum with the bundled digest, and only then
/// approve exactly that version. It stages only over the exact reviewed base (version 4 over Inbox version 3, version 5 over version 4, with
/// `expected_manifest_version` set to that base): on any
/// other installed state Tower refuses and nothing is written. It can reach nothing but this workspace's and application's manifest
/// and approval routes, and nothing in the app calls it except the owner's own confirmation. Tower enforces `workspace.manage`.
public struct TypedChiefOfStaffApproval: Sendable {
    let client: TowerClient
    let ordinary: TowerClient
    let base: String
    let workspaceId: String
    let appNpub: String
    let package: TypedChiefOfStaffPackage

    public init(origin: TowerOrigin, transport: HTTPTransport, signer: EventSigner?, workspaceId: String, appNpub: String, package: TypedChiefOfStaffPackage) {
        base = "/api/v5/workspaces/\(workspaceId.lowercased())/apps/\(appNpub)"
        client = TowerClient(origin: origin, transport: transport, signer: signer, typedManifestBase: base)
        ordinary = TowerClient(origin: origin, transport: transport, signer: signer)
        self.workspaceId = workspaceId; self.appNpub = appNpub; self.package = package
    }

    public func stage(_ profile: TypedChiefOfStaffPackage.Profile) async throws -> TypedInboxReview {
        // Fail closed before any request: only a bundled profile that extends exactly its reviewed base.
        guard package.profiles.contains(where: { $0.version == profile.version && $0.sha256 == profile.sha256 }) else { throw TypedChiefOfStaffApprovalError("not_bundled_profile") }
        guard profile.base == TypedChiefOfStaffPackage.reviewedBases[profile.version] else { throw TypedChiefOfStaffApprovalError("unreviewed_base") }
        let r = try await client.exchange(method: "PUT", path: "\(base)/manifest", appNpub: nil, jsonBody: try TypedInboxApproval.stageBody(profile).canonicalData())
        let o = (try? CoreJSON.parse(r.body)).flatMap { $0.fields == nil ? nil : $0 }
        guard (200...299).contains(r.status) else { throw TypedChiefOfStaffApprovalError(o?["code"]?.text ?? "http_\(r.status)") }
        guard o?["checksum"]?.text == profile.sha256, (o?["manifest_version"]?.number ?? o?["manifest_version"]?.text.flatMap(Int64.init)) == profile.version else {
            throw TypedChiefOfStaffApprovalError("staged_manifest_mismatch")
        }
        return TypedInboxReview(profile: profile, alreadyApproved: o?["approved"]?.flag == true)
    }

    /// Approves exactly the version `review` proved staged, then reads the installation back.
    public func approve(_ review: TypedInboxReview) async throws -> TypedChiefOfStaffState {
        if !review.alreadyApproved {
            let body = try CoreJSON.object(["manifest_version": .integer(review.profile.version)]).canonicalData()
            let r = try await client.exchange(method: "POST", path: "\(base)/manifest/approve", appNpub: nil, jsonBody: body)
            let o = (try? CoreJSON.parse(r.body)).flatMap { $0.fields == nil ? nil : $0 }
            guard (200...299).contains(r.status) else { throw TypedChiefOfStaffApprovalError(o?["code"]?.text ?? "http_\(r.status)") }
            guard o?["checksum"]?.text == review.profile.sha256, o?["approved"]?.flag == true else { throw TypedChiefOfStaffApprovalError("approved_manifest_mismatch") }
        }
        let state = try await TypedChiefOfStaffInstaller(client: ordinary, workspaceId: workspaceId, appNpub: appNpub, package: package).state()
        guard state == .ready(profileVersion: review.profile.version) else { throw TypedChiefOfStaffApprovalError("approved_readback_mismatch") }
        return state
    }
}
