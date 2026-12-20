import Foundation

/// One approved, immutable read profile of the Ambulando App Data manifest. It is identified by the exact pair of manifest version and
/// canonical digest the capabilities route reports; no other pair, and no digest alone, is ever accepted.
public enum AppDataProfile: String, Sendable, CaseIterable, Hashable {
    /// Manifest 1 (`ambulando-app-data.release.v5.2`, tower `docs/contract/app-data-v5.md` at 76e9762, schema source sol beb2527): the
    /// read-position table only. It is the declared legacy read profile, selected by sending no profile header.
    case v52 = "v5.2"
    /// Manifest 2 (`ambulando-app-data.release.v5.3`, tower `docs/contract/resource-inbox-v2.md`): additive. The legacy table gains the
    /// viewer's personal inbox columns and the app-owned `file_resource_view_states` partition holds file state. Selected by sending
    /// `x-nstack-app-data-manifest-version: 2` on every v5 request.
    case v53 = "v5.3"

    public var manifestVersion: String { switch self { case .v52: "1"; case .v53: "2" } }
    public var manifestSha256: String {
        switch self {
        case .v52: "2aa33c758776e0cbf3c77a102ea17495b07646085f37901ce30e0a67aec9fe91"
        case .v53: "a1372dc90a9ed00d504ca2f10c523891851beab08f3e412bf9bdfad08464c2bf"
        }
    }
    /// The header value that selects this profile, or nil for the headerless legacy profile.
    public var headerValue: String? { self == .v52 ? nil : manifestVersion }
    public var families: [AppDataFamily] { self == .v52 ? [.resourceViewState] : [.resourceViewState, .fileResourceViewState] }
    /// The viewer's personal inbox state is stored in App Data (the inbox PUT itself is unchanged: the server adapter routes it).
    public var hasInbox: Bool { self != .v52 }
}

/// Where draft identities and pairs may be injected: only inside the isolated test bundle (`*.test`) or a unit-test process. A release build, the real app and any user
/// setting can never reach them: the injection points below are no-ops everywhere else, so a (profile, storage) pair is never a trust bypass. (Reading them is always safe: with nothing injected the matrix is the explicit production one and the registry is empty.)
public enum AppDataFixtureGate {
    public static var open: Bool {
        Bundle.main.bundleIdentifier?.hasSuffix(".test") == true || NSClassFromString("XCTestCase") != nil
    }
}

/// The approved releases this client was built against. A workspace is generic only for a family of a known profile, and only while
/// its own capabilities route reports exactly one profile's identity, ready, verified and bound. Pins, scope order, feeds and every
/// other family are not part of it and are always typed.
public enum AppDataRelease {
    public static let contract = "app-data-v5"
    public static let appSlug = "ambulando"
    /// Identity of the first profile; the baseline the original fixtures and fakes name.
    public static let manifestVersion = AppDataProfile.v52.manifestVersion
    public static let manifestSha256 = AppDataProfile.v52.manifestSha256
    /// The capabilities feature a server lists when it can select a read profile from the request header.
    public static let negotiationFeature = "manifest_read_profiles_v1"
    public static let families: Set<AppDataFamily> = Set(AppDataProfile.allCases.flatMap(\.families))

    /// The profile a capabilities answer names, only when its version and digest are exactly one known pair.
    public static func profile(version: String, sha256: String) -> AppDataProfile? {
        AppDataProfile.allCases.first { !$0.manifestSha256.isEmpty && $0.manifestVersion == version && $0.manifestSha256 == sha256 }
    }
}

/// What `GET …/capabilities` answered, classified without interpreting it for any family.
public enum AppDataCapabilityStatus: Sendable, Equatable {
    public struct Table: Sendable, Equatable { public let bindingState: String, verified: Bool }
    public struct Limits: Sendable, Equatable { public let snapshotMaxRows: Int?, snapshotMaxBytes: Int?, batchMaxOps: Int? }
    case status(appSlug: String, manifestVersion: String, manifestSha256: String, ready: Bool, tables: [String: Table], limits: Limits, readProfileVerified: Bool? = nil, storageManifestVersion: String? = nil, features: [String] = [], storageManifestSha256: String? = nil)
    /// 404 `not_installed`: a member, but no registration or no approved manifest.
    case notInstalled
    /// 404 neutral: not a member, or the app is not enabled for the workspace. Proves nothing about generic state.
    case unavailable
    /// 503 `app_data_unavailable | app_data_not_configured | app_data_bad_config`.
    case transient(code: String)
    /// Anything else (auth, other 4xx/5xx, malformed body, transport failure).
    case error(status: Int, code: String?)

    public static func parse(status: Int, body: Data) -> AppDataCapabilityStatus {
        let object = AppDataTransport.json(body)
        let code = AppDataTransport.code(body)
        if status == 200, let object, object["contract"] as? String == AppDataRelease.contract {
            let tables = Dictionary(((object["tables"] as? [[String: Any]]) ?? []).compactMap { t -> (String, Table)? in
                guard let name = t["name"] as? String else { return nil }
                let binding = t["binding"] as? [String: Any]
                return (name, Table(bindingState: binding?["state"] as? String ?? "missing", verified: binding?["verified"] as? Bool == true))
            }, uniquingKeysWith: { a, _ in a })
            let limits = object["limits"] as? [String: Any]
            let snapshot = limits?["snapshot"] as? [String: Any], batch = limits?["batch"] as? [String: Any]
            return .status(appSlug: object["app_slug"] as? String ?? "", manifestVersion: object["manifest_version"].map { "\($0)" } ?? "",
                           manifestSha256: object["manifest_sha256"] as? String ?? "", ready: object["ready"] as? Bool == true, tables: tables,
                           limits: Limits(snapshotMaxRows: snapshot?["max_rows"] as? Int, snapshotMaxBytes: snapshot?["max_bytes"] as? Int, batchMaxOps: batch?["max_ops"] as? Int),
                           readProfileVerified: (object["read_profile"] as? [String: Any])?["verified"] as? Bool,
                           storageManifestVersion: object["storage_manifest_version"].map { "\($0)" }, features: (object["features"] as? [String]) ?? [],
                           storageManifestSha256: (object["storage_manifest_sha256"] as? String)?.lowercased())
        }
        if status == 404 { return code == "not_installed" ? .notInstalled : .unavailable }
        if status == 503 { return .transient(code: code ?? "app_data_unavailable") }
        return .error(status: status, code: code)
    }
}

/// The explicit (read profile, storage manifest) pairs this build accepts. A read profile is an immutable projection, but an old client's
/// availability also depends on what the server's storage verifies behind it, so a pair is accepted only when it is listed here: no blind
/// header for a storage version the build has not been validated against, and no acceptance of an unknown storage behind a known profile.
/// `storage == nil` is a server that predates storage identity (no `storage_manifest_version`).
public enum AppDataCompatibility {
    public struct Pair: Hashable, Sendable {
        public let profile: AppDataProfile
        public let storage: String?
        /// The exact storage manifest digest the pair was validated against; nil = the storage VERSION alone identifies it (the pairs validated before storage digests were pinned).
        public let storageSha: String?
        public init(_ profile: AppDataProfile, storage: String?, storageSha: String? = nil) { self.profile = profile; self.storage = storage; self.storageSha = storageSha?.lowercased() }
    }

    /// The reviewed storage manifest 3 digest (the approved draft candidate `835d0fa7…`). Release 2 is a frozen immutable read profile over it, so a workspace that approves
    /// storage 3 keeps working for this build when (and only when) the server reports exactly this digest behind read profile 2.
    public static let storage3Sha256 = "835d0fa72e64f168213251594d6dfe12c0a6b0e94b7f4a9290cda34617adadbc"

    /// What this build was validated against: release 1 on storage 1 (or none) and 2; release 2 on storage 2 and on storage 3 with the exact digests above and the typed Inbox digest. NOTHING ELSE: release 1
    /// on storage 3, release 2 behind any other storage-3 digest, and every later storage manifest hold this build (queue retained, no typed fallback) until a build adds the pair.
    public static let production: [Pair] = [Pair(.v52, storage: nil), Pair(.v52, storage: "1"), Pair(.v52, storage: "2"), Pair(.v53, storage: "2"),
                                            Pair(.v53, storage: "3", storageSha: storage3Sha256),
                                            // The typed Personal Inbox manifest (version 3 over the Deck release 2 manifest). It keeps both release-2 tables byte for byte and only
                                            // adds Inbox tables, so the Deck's release-2 read profile stays valid behind exactly this reviewed digest once the manager approves it.
                                            Pair(.v53, storage: "3", storageSha: TypedInboxPackage.reviewedVersion3Sha256),
                                            // The typed Chief of Staff tables manifest (version 4 over the Inbox version 3 manifest). It keeps every earlier table byte for byte and only adds
                                            // the five topic index tables, so the Deck's release-2 read profile stays valid behind exactly this reviewed digest once the owner approves it.
                                            Pair(.v53, storage: "4", storageSha: TypedChiefOfStaffPackage.reviewedVersion4Sha256),
                                            // Version 5 over version 4: column-only additions (topic keywords, last human activity, evidence author kind). Every earlier column and table is
                                            // byte for byte the same, so the release-2 read profile stays valid behind exactly this reviewed digest once the owner approves it.
                                            Pair(.v53, storage: "5", storageSha: TypedChiefOfStaffPackage.reviewedVersion5Sha256)]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var injected = Set<Pair>()
    /// Test and fixture seam for DRAFT pairs; production never injects anything.
    public static func inject(_ pair: Pair) { guard AppDataFixtureGate.open else { return }; lock.withLock { _ = injected.insert(pair) } }
    public static func resetInjected() { lock.withLock { injected = [] } }

    private static func matches(_ pair: Pair, _ profile: AppDataProfile, _ storage: String?, _ storageSha: String?) -> Bool {
        pair.profile == profile && pair.storage == storage && (pair.storageSha == nil || pair.storageSha == storageSha?.lowercased())
    }

    public static func allows(_ profile: AppDataProfile, storage: String?, storageSha: String? = nil) -> Bool {
        #if os(macOS)
        if profile == .v53, RoutinesSchema.storages.contains(where: { String($0.version) == storage && $0.sha256 == storageSha }) { return true }
        #endif
        return production.contains { matches($0, profile, storage, storageSha) } || lock.withLock { injected.contains { matches($0, profile, storage, storageSha) } }
    }

    /// The newest profile that can be selected with a header for this storage identity (nil: stay on the legacy profile).
    public static func selectableProfile(storage: String?, storageSha: String? = nil) -> AppDataProfile? {
        AppDataProfile.allCases.filter { $0.headerValue != nil && allows($0, storage: storage, storageSha: storageSha) }.last
    }
}

/// The routing decision for one family of one boundary, with why. Mirrors `routeFromCapabilities` of the reference implementation.
public struct AppDataDecision: Sendable, Equatable {
    public let route: AppDataRoute
    public let reason: String
    public let limits: AppDataCapabilityStatus.Limits?
    /// The approved profile the answer proved; set only for `generic`.
    public var profile: AppDataProfile? = nil

    /// `typed` only when the capabilities route proved the family is not generic here (`not_installed`, or a family outside the approved
    /// release). A boundary that was ever generic is never sent back to the typed table: it is suspended. Every other outcome that is not
    /// an exact, ready, verified match (503, neutral 404, auth, mismatch, unverified binding) is `suspended`, never `typed`.
    public static func decide(_ status: AppDataCapabilityStatus, family: AppDataFamily, everGeneric: Bool) -> AppDataDecision {
        guard AppDataRelease.families.contains(family) else { return .init(route: .typed, reason: "family_not_activated", limits: nil) }
        switch status {
        case .notInstalled:
            return everGeneric ? .init(route: .suspended, reason: "not_installed_after_generic", limits: nil) : .init(route: .typed, reason: "not_installed", limits: nil)
        case .unavailable: return .init(route: .suspended, reason: "unavailable", limits: nil)
        case .transient(let code): return .init(route: .suspended, reason: code, limits: nil)
        case .error(let status, let code): return .init(route: .suspended, reason: code ?? "http_\(status)", limits: nil)
        case .status(let slug, let version, let sha, let ready, let tables, let limits, let readProfileVerified, let storage, _, let storageSha):
            guard slug == AppDataRelease.appSlug, let profile = AppDataRelease.profile(version: version, sha256: sha) else {
                return .init(route: .suspended, reason: "manifest_mismatch", limits: nil)
            }
            // A server that negotiates profiles must call its read profile verified; a later profile is never trusted without it.
            guard readProfileVerified != false, profile == .v52 || readProfileVerified == true else { return .init(route: .suspended, reason: "profile_unverified", limits: nil) }
            // The (read profile, storage) pair must be one this build was validated against.
            guard AppDataCompatibility.allows(profile, storage: storage, storageSha: storageSha) else { return .init(route: .suspended, reason: "storage_unsupported", limits: nil) }
            // Every table of the profile must be bound and verified, whichever family is being asked about.
            let bound = profile.families.allSatisfy { f in tables[f.table].map { $0.bindingState == "active" && $0.verified } ?? false }
            guard ready, bound else { return .init(route: .suspended, reason: "not_ready", limits: nil) }
            // A family the proven profile does not carry (files under release 1) is not generic; it has no state to move.
            guard profile.families.contains(family) else { return .init(route: .typed, reason: "family_not_in_profile", limits: nil) }
            return .init(route: .generic, reason: "ready", limits: limits, profile: profile)
        }
    }
}
