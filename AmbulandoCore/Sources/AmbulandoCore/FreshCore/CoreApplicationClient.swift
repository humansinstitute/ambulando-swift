import Foundation

/// One exact installed state a workspace may be at: `(0, nil)` is "not installed".
public struct CoreInstallBase: Sendable, Equatable, Hashable {
    public let version: Int64
    public let sha256: String?
    public init(version: Int64, sha256: String?) { self.version = version; self.sha256 = sha256 }
}

/// A reviewed manifest offered at an exact version (see android docs/app-schema-installation-profiles.md).
/// `installFrom` nil (a package without declared profiles) accepts only the server's preceding version.
public struct CoreApplicationProfile: Sendable, Equatable {
    public let version: Int64
    public let sha256: String
    public let installFrom: [CoreInstallBase]?
    public func accepts(_ base: CoreInstallBase) -> Bool { installFrom?.contains(base) ?? (base.version == version - 1) }
}

/// How this package relates to a workspace's exact installation status.
public enum CoreApplicationResolution: Sendable, Equatable {
    /// Installed at a declared profile: use exactly that schema for reads, writes, headers and evidence.
    case current(CoreApplicationSchema)
    /// The owner may review and approve this exact profile over the observed base.
    case install(CoreApplicationSchema, base: CoreInstallBase)
    /// No safe action. `newer` when the workspace is at or past this build's highest profile (update the app).
    case unsupported(newer: Bool)
}

/// App-owned declarations; fresh schemas are never interpreted as legacy v5.2/v5.3 profiles.
/// A value is one exact profile: `version`, `sha256` and `manifest` are what NStack sees for this workspace.
public struct CoreApplicationSchema: Sendable, Equatable {
    public let appNpub: String
    public let manifest: CoreJSON
    public let sha256: String
    public let version: Int64
    public let tables: [String: CoreJSON]
    public let requiredFeatures: [String: Int64]
    public let profiles: [CoreApplicationProfile]
    public init(bundle: Data) throws {
        let value = try CoreJSON.parse(bundle)
        guard value["contract"]?.text == "org.ambulando.schema.v1", value["deployment_mode"]?.text == "fresh_app",
              let app = value["app_npub"]?.text, let manifest = value["manifest"], let hash = value["manifest_sha256"]?.text,
              SHA256Hex.of(try manifest.manifestCanonicalData()) == hash, let version = manifest["version"]?.number, version > 0,
              let tables = manifest["tables"]?.fields, !tables.isEmpty else { throw FreshCoreError("invalid_application_bundle") }
        appNpub = try CoreValidation.npub(app); self.manifest = manifest; sha256 = hash; self.version = version; self.tables = tables
        guard let contracts = value["required_contracts"]?.values, !contracts.isEmpty else { throw FreshCoreError("invalid_application_features") }
        var requirements: [String: Int64] = [:]
        for feature in contracts {
            guard let id = feature["id"]?.text, let version = feature["version"]?.number, version > 0,
                  requirements[id] == nil else { throw FreshCoreError("invalid_application_features") }
            requirements[id] = version
        }
        requiredFeatures = requirements
        profiles = try value["installation_profiles"].map(Self.parseProfiles) ?? [CoreApplicationProfile(version: version, sha256: hash, installFrom: nil)]
        guard Set(profiles.map(\.version)).count == profiles.count, profiles.contains(where: { $0.version == version && $0.sha256 == hash }),
              profiles.allSatisfy({ profile in profile.installFrom?.allSatisfy { $0.version == profile.version - 1 } ?? true }),
              profiles.flatMap({ $0.installFrom ?? [] }).count == Set(profiles.flatMap { $0.installFrom ?? [] }).count else {
            throw FreshCoreError("invalid_application_profiles")
        }
        // Every declared pair must derive from this package's reviewed content.
        for declared in profiles where profile(version: declared.version, sha256: declared.sha256) == nil {
            throw FreshCoreError("application_profile_digest_mismatch")
        }
    }
    private init(_ base: CoreApplicationSchema, manifest: CoreJSON, version: Int64, sha256: String) {
        appNpub = base.appNpub; tables = base.tables; requiredFeatures = base.requiredFeatures; profiles = base.profiles
        self.manifest = manifest; self.version = version; self.sha256 = sha256
    }
    private static func parseProfiles(_ value: CoreJSON) throws -> [CoreApplicationProfile] {
        guard let entries = value.values, !entries.isEmpty else { throw FreshCoreError("invalid_application_profiles") }
        return try entries.map { entry in
            guard let version = entry["manifest_version"]?.number, version > 0, let sha = entry["manifest_sha256"]?.text, CoreValidation.hash(sha),
                  let bases = entry["install_from"]?.values else { throw FreshCoreError("invalid_application_profiles") }
            return CoreApplicationProfile(version: version, sha256: sha, installFrom: try bases.map { base in
                guard let baseVersion = base["manifest_version"]?.number, baseVersion >= 0 else { throw FreshCoreError("invalid_application_profiles") }
                let baseSha = base["manifest_sha256"]?.text
                guard (baseVersion == 0) == (baseSha == nil), baseSha.map(CoreValidation.hash) ?? true else { throw FreshCoreError("invalid_application_profiles") }
                return CoreInstallBase(version: baseVersion, sha256: baseSha)
            })
        }
    }
    /// This package's reviewed content at a declared `(version, sha256)`: the manifest with only `version` replaced,
    /// accepted only when NStack's digest of it equals the declared hash. Undeclared pairs are never derived.
    public func profile(version: Int64, sha256: String) -> CoreApplicationSchema? {
        guard profiles.contains(where: { $0.version == version && $0.sha256 == sha256 }) else { return nil }
        if version == self.version { return sha256 == self.sha256 ? self : nil }
        guard var fields = manifest.fields else { return nil }
        fields["version"] = .integer(version)
        let selected = CoreJSON.object(fields)
        guard let digest = try? SHA256Hex.of(selected.manifestCanonicalData()), digest == sha256 else { return nil }
        return CoreApplicationSchema(self, manifest: selected, version: version, sha256: sha256)
    }
    /// Exact schemas retained for reopening already attached workspaces, separate from installation offers.
    public func runtimeProfile(version: Int64, sha256: String) -> CoreApplicationSchema? {
        if let current = profile(version: version, sha256: sha256) { return current }
        guard let retained = try? Self.cachedRetained.get(), retained.appNpub == appNpub,
              retained.version == version, retained.sha256 == sha256 else { return nil }
        return retained
    }
    /// Resolves the exact installation status against the declared profiles. Never downgrades, never installs over an
    /// unknown base and never trusts a server-supplied manifest.
    public func resolve(_ status: CoreInstallationStatus) -> CoreApplicationResolution {
        if status.installed, let current = profile(version: status.version, sha256: status.sha256 ?? "") { return .current(current) }
        let base = CoreInstallBase(version: status.installed ? status.version : 0, sha256: status.installed ? status.sha256 : nil)
        if let target = profiles.first(where: { $0.accepts(base) }), let selected = profile(version: target.version, sha256: target.sha256) {
            return .install(selected, base: base)
        }
        return .unsupported(newer: base.version >= (profiles.map(\.version).max() ?? version))
    }
    func table(_ name: String) throws -> CoreJSON {
        guard let table = tables[name] else { throw FreshCoreError("unsupported_app_table") }; return table
    }
    func validate(row: CoreJSON, table: String, workspace: String, actor: String?) throws {
        let declaration = try self.table(table)
        guard row["workspace_id"]?.text == workspace, let key = row["id"]?.text,
              let revision = row["row_version"]?.text, Int64(revision).map({ $0 > 0 && String($0) == revision }) == true else { throw FreshCoreError("invalid_app_row") }
        switch declaration["columns"]?["id"]?["type"]?.text {
        case "uuid": _ = try CoreValidation.uuid(key)
        case "text": guard CoreValidation.token(key) else { throw FreshCoreError("invalid_app_row_key") }
        default: throw FreshCoreError("unsupported_app_row_key")
        }
        switch declaration["policy"]?["mode"]?.text {
        case "owner_only":
            guard let actor, row["created_by_actor_id"]?.text == actor,
                  row["container_id"] == nil || row["container_id"] == .null else { throw FreshCoreError("private_row_boundary_mismatch") }
        case "owner_or_grant":
            guard let ownerColumn = declaration["policy"]?["owner_column"]?.text, let owner = row[ownerColumn]?.text,
                  (try? CoreValidation.uuid(owner)) != nil, row["container_id"] == nil || row["container_id"] == .null else { throw FreshCoreError("granted_row_boundary_mismatch") }
            // The generic engine authorizes the explicit grant. Native inbox projection separately requires recipient==viewer.
        case "container":
            guard let resource = row["container_id"]?.text else { throw FreshCoreError("missing_row_resource") }; _ = try CoreValidation.uuid(resource)
        default: throw FreshCoreError("unsupported_app_row_policy")
        }
    }
}

public struct CoreApplicationRow: Codable, Sendable, Equatable {
    public let table: String
    public let row: CoreJSON
    public let operation: String
    public var id: String { row["id"]!.text! }
    public var owner: String { row["created_by_actor_id"]?.text ?? "" }
    public var deleted: Bool { operation == "delete" || row["deleted_at"]?.text != nil }
}
public struct CoreApplicationPage: Sendable {
    public let phase: String
    public let cursor: String
    public let hasMore: Bool
    public let rows: [CoreApplicationRow]
    public let graph: CoreJSON
    public let authority: CoreJSON
}

public struct CoreApplicationClient: Sendable {
    public let backend: CoreBackendClient
    public let boundary: WorkspaceBoundary
    public let schema: CoreApplicationSchema
    let current: @Sendable () async -> WorkspaceBoundary?
    var base: String { "/api/v5/workspaces/\(boundary.workspaceId)/apps/\(boundary.appNpub)" }
    public init(backend: CoreBackendClient, boundary: WorkspaceBoundary, schema: CoreApplicationSchema,
                currentBoundary: @escaping @Sendable () async -> WorkspaceBoundary?) throws {
        guard boundary.origin == backend.boundary.origin, boundary.signerNpub == backend.boundary.signerNpub,
              boundary.appNpub == schema.appNpub else { throw FreshCoreError("application_boundary_mismatch") }
        _ = try CoreValidation.uuid(boundary.workspaceId)
        self.backend = try backend.scoped(to: boundary, currentWorkspace: currentBoundary); self.boundary = boundary; self.schema = schema; current = currentBoundary
    }
    public func requireBoundary() async throws { try await backend.requireBoundary() }
    func send(_ method: String = "GET", _ suffix: String, _ body: CoreJSON? = nil, raw: Data? = nil) async throws -> CoreJSON {
        try await requireBoundary()
        return try await backend.send(method: method, path: base + suffix, body: body, rawBody: raw, profile: schema.version)
    }
    /// Call before opening a write gate and again after reconnect. Pending upgrades never imply membership removal.
    public func validateInstallation() async throws {
        do { _ = try await backend.workspace(boundary.workspaceId) }
        catch let error as FreshCoreError where error.status == 404 { throw FreshCoreError("workspace_access_removed", status: 404) }
        _ = try await backend.capabilities(workspaceId: boundary.workspaceId, requiring: schema.requiredFeatures)
        let api = try CoreInstallationClient(backend: backend, boundary: boundary, currentBoundary: current)
        let status = try await api.status()
        guard status.version == schema.version, status.sha256 == schema.sha256 else { throw FreshCoreError("application_update_required") }
        let capabilities = try await send("GET", "/capabilities")
        guard capabilities["contract"]?.text == "app-data-v5", capabilities["ready"]?.flag == true,
              capabilities["manifest_version"]?.text == String(schema.version), capabilities["manifest_sha256"]?.text == schema.sha256,
              capabilities["read_profile"]?["verified"]?.flag == true, capabilities["read_profile"]?["version"]?.text == String(schema.version),
              let actualTables = capabilities["tables"]?.values, actualTables.count == schema.tables.count,
              Set(actualTables.compactMap { $0["name"]?.text }) == Set(schema.tables.keys) else { throw FreshCoreError("application_bindings_unavailable") }
        for (name, declaration) in schema.tables {
            guard let actual = actualTables.first(where: { $0["name"]?.text == name }), actual["binding"]?["state"]?.text == "active",
                  actual["binding"]?["verified"]?.flag == true, actual["profile"] == declaration["profile"],
                  actual["key_scope"]?.text == (declaration["key_scope"]?.text ?? "global"), actual["policy_mode"] == declaration["policy"]?["mode"],
                  declaration["edit_session_required"]?.flag != true || actual["edit_session_required"]?.flag == true else { throw FreshCoreError("application_bindings_unavailable") }
            for foreign in declaration["foreign_keys"]?.values ?? [] where foreign["same_creator"]?.flag == true {
                guard capabilities["features"]?.values?.contains(.string("creator_bound_references_v1")) == true,
                      actual["foreign_keys"]?.values?.contains(where: { $0["column"] == foreign["columns"]?.values?.first && $0["table"] == foreign["table"] && $0["same_creator"]?.flag == true }) == true else { throw FreshCoreError("application_creator_binding_unavailable") }
            }
        }
        let selected = try await send("GET", "/manifest")
        guard selected["workspace_id"]?.text == boundary.workspaceId, selected["app_npub"]?.text == boundary.appNpub, selected["manifest"] == schema.manifest,
              selected["manifest_sha256"]?.text == schema.sha256 else { throw FreshCoreError("application_read_profile_mismatch") }
    }
    public func graph() async throws -> CoreJSON {
        let value = try await send("GET", "/resources/graph")
        guard value["workspace_id"]?.text == boundary.workspaceId, value["app_npub"]?.text == boundary.appNpub,
              value["resources"]?.values != nil, value["access_revision"]?.text != nil else { throw FreshCoreError("resource_graph_boundary_mismatch") }
        return value
    }
    public func authority() async throws -> CoreJSON {
        let value = try await backend.send(path: "/api/v5/workspaces/\(boundary.workspaceId)/authority")
        guard value["workspace_id"]?.text == boundary.workspaceId, let members = value["members"]?.values,
              members.count <= 1000, Set(members.compactMap { $0["actor_id"]?.text }).count == members.count,
              members.filter({ $0["npub"]?.text == boundary.signerNpub }).count == 1 else { throw FreshCoreError("authority_boundary_mismatch") }
        return value
    }
    func actor(_ authority: CoreJSON) throws -> String {
        guard let actor = authority["members"]?.values?.first(where: { $0["npub"]?.text == boundary.signerNpub })?["actor_id"]?.text else { throw FreshCoreError("actor_not_current_member") }
        return try CoreValidation.uuid(actor)
    }
    public func read(table: String, key: String) async throws -> CoreApplicationRow {
        _ = try schema.table(table)
        guard CoreValidation.token(key) else { throw TowerError.unsafePath }
        let value = try await send("GET", "/tables/\(table)/rows/\(key)")
        guard let row = value["row"], row["id"]?.text == key else { throw FreshCoreError("app_row_key_mismatch") }
        try schema.validate(row: row, table: table, workspace: boundary.workspaceId, actor: actor(try await authority()))
        return .init(table: table, row: row, operation: "upsert")
    }
    public func syncPage(cursor: String?, limit: Int = 200) async throws -> CoreApplicationPage {
        guard (1...200).contains(limit) else { throw FreshCoreError("invalid_sync_limit") }
        let before = try await graph()
        let value = try await send("POST", "/sync", .object(["cursor": cursor.map(CoreJSON.string) ?? .null, "limit": .integer(Int64(limit))]))
        if value["reset_required"]?.flag == true { throw FreshCoreError("reset_required", status: 409) }
        let authority = try await authority(), graph = try await graph(), actor = try actor(authority)
        guard before["access_revision"] == graph["access_revision"] else { throw FreshCoreError("reset_required", status: 409) }
        guard let phase = value["phase"]?.text, ["snapshot", "delta"].contains(phase), let cursor = value["cursor"]?.text, !cursor.isEmpty,
              cursor.utf8.count <= 16_384, let more = value["has_more"]?.flag, let entries = value["rows"]?.values, entries.count <= limit else { throw FreshCoreError("malformed_app_sync") }
        let rows = try entries.map { entry in
            guard let table = entry["logical_table"]?.text, let row = entry["row"] else { throw FreshCoreError("malformed_app_sync_row") }
            try schema.validate(row: row, table: table, workspace: boundary.workspaceId, actor: actor)
            return CoreApplicationRow(table: table, row: row, operation: entry["operation"]?.text ?? "upsert")
        }
        try await requireBoundary()
        return .init(phase: phase, cursor: cursor, hasMore: more, rows: rows, graph: graph, authority: authority)
    }
}

extension CoreApplicationSchema {
    // Build 209's exact released manifest. This is runtime compatibility, never an installation offer
    // or a derivation of new tables at an old version. Existing queues keep their original contract.
    private static let cachedRetained: Result<Self, FreshCoreError> = {
        do {
            guard let url = Bundle.module.url(forResource: "ambulando-core-v1-60", withExtension: "json") else { throw FreshCoreError("application_bundle_missing") }
            let schema = try Self(bundle: Data(contentsOf: url))
            guard schema.version == 1, schema.tables.count == 60,
                  schema.sha256 == "3c4629a17273f92b199f5657d9b081dbd5bc59ecfc405093fab2daf2bbd01113" else { throw FreshCoreError("application_bundle_mismatch") }
            return .success(schema)
        } catch let error as FreshCoreError { return .failure(error) }
        catch { return .failure(FreshCoreError("application_bundle_unreadable")) }
    }()
    public static let bundledSHA256 = "27e264507703e01a5496ea7b0ffa1c81e911d7a7ceda8b93f6d824ea10c46100"
    private static let cachedBundled: Result<Self, FreshCoreError> = {
        do {
            guard let url = Bundle.module.url(forResource: "ambulando-core-v1", withExtension: "json") else { throw FreshCoreError("application_bundle_missing") }
            let schema = try Self(bundle: Data(contentsOf: url))
            // The fresh-install profile of the shipped artifact; installed workspaces use `profile(version:sha256:)`.
            guard schema.sha256 == bundledSHA256, schema.tables.count == 67, schema.profiles.count == 2 else { throw FreshCoreError("application_bundle_mismatch") }
            return .success(schema)
        } catch let error as FreshCoreError { return .failure(error) }
        catch { return .failure(FreshCoreError("application_bundle_unreadable")) }
    }()
    public static func bundled() throws -> Self { try cachedBundled.get() }
    public static func loadBundled() async throws -> Self {
        try await Task.detached(priority: .userInitiated) {
            _ = try? cachedRetained.get() // Warm compatibility parsing off the UI actor as well.
            return try bundled()
        }.value
    }
    /// Controlled native source candidate; host activation and device delivery remain separate.
    public static let clientRoutingEnabled = true
}
