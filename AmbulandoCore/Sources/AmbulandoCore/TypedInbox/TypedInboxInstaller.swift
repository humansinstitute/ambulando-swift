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
        try await client.withTypedScope { try await discover() }
    }

    private func discover() async throws -> TypedInboxState {
        let (status, o) = try await capabilities(profileVersion: nil)
        if status == 404, o?["code"]?.text == "not_installed" { return .notInstalled }
        guard (200...299).contains(status), let o, o["contract"]?.text == "app-data-v5", o["app_slug"]?.text == "ambulando" else { return .unavailable(o?["code"]?.text ?? "http_\(status)") }
        guard let version = o["storage_manifest_version"]?.text.flatMap(Int64.init) ?? o["storage_manifest_version"]?.number, let sha = o["storage_manifest_sha256"]?.text else {
            return .unavailable("malformed_capabilities")
        }
        switch package.resolve(installedVersion: version, installedSha256: sha, successors: successors) {
        case .current(let profile): return try await verifiedCurrent(profile, storage: TypedInboxInstallBase(version: version, sha256: sha))
        case .install(let profile): return .needsApproval(profile)
        case .unsupported: return .unsupported(version: version, sha256: sha)
        }
    }

    /// The profile is approved; the Inbox tables must also be present, active and verified when read with that profile.
    private func verifiedCurrent(_ profile: TypedInboxPackage.Profile, storage: TypedInboxInstallBase) async throws -> TypedInboxState {
        let (status, o) = try await capabilities(profileVersion: profile.version)
        guard (200...299).contains(status), let o else { return .unavailable(o?["code"]?.text ?? "http_\(status)") }
        let ok = o.verifiesTypedProfile(profile, storage: storage, required: package.tables)
        return ok ? .ready(profileVersion: profile.version) : .unavailable("inbox_tables_unverified")
    }
}

extension TowerClient {
    /// Origin and workspace/app path are immutable for an installer. Carry the same
    /// workspace lease across both GETs, including a pause followed by a resume.
    func withTypedScope<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        let activity = (signer as? BoundarySigner)?.activity ?? (transport as? WorkspaceHTTPTransport)?.activity
        let lease = try activity?.lease()
        try Task.checkCancellation()
        guard let signer else { throw IdentityError.locked }
        let account = try await signer.publicKeyHex()
        let result: T
        if let activity, let lease {
            result = try await activity.withLease(lease, operation)
        } else {
            result = try await operation()
        }
        guard try await signer.publicKeyHex() == account else { throw IdentityError.signerMismatch }
        try Task.checkCancellation()
        if let lease { try activity?.check(lease) }
        return result
    }
}

extension CoreJSON {
    func verifiesTypedProfile(_ profile: TypedInboxPackage.Profile, storage: TypedInboxInstallBase, required: [String]) -> Bool {
        func matches(_ field: CoreJSON?, _ version: Int64) -> Bool {
            field?.text == String(version) || field?.number == version
        }
        guard self["contract"]?.text == "app-data-v5", self["app_slug"]?.text == "ambulando",
              matches(self["storage_manifest_version"], storage.version),
              let sha = storage.sha256, self["storage_manifest_sha256"]?.text == sha,
              matches(self["manifest_version"], profile.version), self["manifest_sha256"]?.text == profile.sha256,
              let read = self["read_profile"], read["verified"]?.flag == true,
              matches(read["version"], profile.version),
              read["selection"]?.text == AppDataTransport.profileHeader.lowercased(),
              self["ready"]?.flag == true, let tables = self["tables"]?.values else { return false }
        return required.allSatisfy { name in
            let entries = tables.filter { $0["name"]?.text == name }
            guard entries.count == 1, let binding = entries.first?["binding"] else { return false }
            return binding["state"]?.text == "active" && binding["verified"]?.flag == true
        }
    }
}
