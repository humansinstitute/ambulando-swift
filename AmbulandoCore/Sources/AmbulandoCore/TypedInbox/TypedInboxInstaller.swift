import Foundation

/// Where a typed workspace stands for the Personal Inbox, from its own App Data installation only.
public enum TypedInboxState: Sendable, Equatable {
    /// The Inbox tables are installed and verified; rows are read with `profileVersion`.
    case ready(profileVersion: Int64)
    /// The installed manifest is the reviewed base: the workspace manager may review and approve `profile`.
    case needsApproval(TypedInboxPackage.Profile)
    /// Ambulando App Data is not installed on this workspace.
    case notInstalled
    /// An installed manifest this build has no reviewed extension for; never guessed or downgraded.
    case unsupported(version: Int64, sha256: String)
    /// Not a member, the app is not enabled, or the server refused: nothing is concluded.
    case unavailable(String)
}

/// Reads a typed workspace's App Data installation (read-only `capabilities`). It never stages, registers or approves a manifest.
public struct TypedInboxInstaller: Sendable {
    let client: TowerClient
    let base: String
    let package: TypedInboxPackage
    let successors: [TypedInboxInstallBase: TypedInboxInstallBase]

    public init(client: TowerClient, workspaceId: String, appNpub: String, package: TypedInboxPackage,
                successors: [TypedInboxInstallBase: TypedInboxInstallBase] = [:]) {
        self.client = client; self.package = package; self.successors = successors
        base = "/api/v5/workspaces/\(workspaceId.lowercased())/apps/\(appNpub)"
    }

    private func capabilities(profileVersion: Int64?) async throws -> (status: Int, body: CoreJSON?) {
        let r = try await client.exchange(method: "GET", path: "\(base)/capabilities", appNpub: nil, jsonBody: nil, appDataManifestVersion: profileVersion.map(String.init))
        return (r.status, (try? CoreJSON.parse(r.body)).flatMap { $0.fields == nil ? nil : $0 })
    }

    public func state() async throws -> TypedInboxState {
        let (status, o) = try await capabilities(profileVersion: nil)
        if status == 404, o?["code"]?.text == "not_installed" { return .notInstalled }
        guard (200...299).contains(status), let o, o["contract"]?.text == "app-data-v5" else { return .unavailable(o?["code"]?.text ?? "http_\(status)") }
        guard let version = o["storage_manifest_version"]?.text.flatMap(Int64.init) ?? o["storage_manifest_version"]?.number, let sha = o["storage_manifest_sha256"]?.text else {
            return .unavailable("malformed_capabilities")
        }
        switch package.resolve(installedVersion: version, installedSha256: sha, successors: successors) {
        case .current(let profile): return try await verifiedCurrent(profile)
        case .install(let profile): return .needsApproval(profile)
        case .unsupported: return .unsupported(version: version, sha256: sha)
        }
    }

    /// The profile is approved; the Inbox tables must also be present, active and verified when read with that profile.
    private func verifiedCurrent(_ profile: TypedInboxPackage.Profile) async throws -> TypedInboxState {
        let (status, o) = try await capabilities(profileVersion: profile.version)
        guard (200...299).contains(status), let o else { return .unavailable(o?["code"]?.text ?? "http_\(status)") }
        let tables = Dictionary((o["tables"]?.values ?? []).compactMap { t in t["name"]?.text.map { ($0, t) } }, uniquingKeysWith: { a, _ in a })
        let ok = o["ready"]?.flag == true && package.tables.allSatisfy { name in
            guard let binding = tables[name]?["binding"] else { return false }
            return binding["state"]?.text == "active" && binding["verified"]?.flag == true
        }
        return ok ? .ready(profileVersion: profile.version) : .unavailable("inbox_tables_unverified")
    }
}
