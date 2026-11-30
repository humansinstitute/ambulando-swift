import Foundation

/// The approved App Data release this client was built against: the manifest of `ambulando-app-data.release.v5.2`
/// (tower `docs/contract/app-data-v5.md` at 76e9762, schema source sol beb2527). A workspace is generic only for a family of this
/// release, and only while its own capabilities route reports exactly this manifest, ready and verified. Pins, scope order, feeds
/// and every other family are not part of it and are always typed.
public enum AppDataRelease {
    public static let contract = "app-data-v5"
    public static let appSlug = "ambulando"
    public static let manifestVersion = "1"
    /// `checksum` of the release artefact (canonical manifest digest). The capabilities route must echo it as `manifest_sha256`.
    public static let manifestSha256 = "2aa33c758776e0cbf3c77a102ea17495b07646085f37901ce30e0a67aec9fe91"
    public static let families: Set<AppDataFamily> = [.resourceViewState]
}

/// What `GET …/capabilities` answered, classified without interpreting it for any family.
public enum AppDataCapabilityStatus: Sendable, Equatable {
    public struct Table: Sendable, Equatable { public let bindingState: String, verified: Bool }
    public struct Limits: Sendable, Equatable { public let snapshotMaxRows: Int?, snapshotMaxBytes: Int?, batchMaxOps: Int? }
    case status(appSlug: String, manifestVersion: String, manifestSha256: String, ready: Bool, tables: [String: Table], limits: Limits)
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
                           limits: Limits(snapshotMaxRows: snapshot?["max_rows"] as? Int, snapshotMaxBytes: snapshot?["max_bytes"] as? Int, batchMaxOps: batch?["max_ops"] as? Int))
        }
        if status == 404 { return code == "not_installed" ? .notInstalled : .unavailable }
        if status == 503 { return .transient(code: code ?? "app_data_unavailable") }
        return .error(status: status, code: code)
    }
}

/// The routing decision for one family of one boundary, with why. Mirrors `routeFromCapabilities` of the reference implementation.
public struct AppDataDecision: Sendable, Equatable {
    public let route: AppDataRoute
    public let reason: String
    public let limits: AppDataCapabilityStatus.Limits?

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
        case .status(let slug, let version, let sha, let ready, let tables, let limits):
            guard slug == AppDataRelease.appSlug, version == AppDataRelease.manifestVersion, sha == AppDataRelease.manifestSha256 else {
                return .init(route: .suspended, reason: "manifest_mismatch", limits: nil)
            }
            guard ready, let bound = tables[family.table], bound.bindingState == "active", bound.verified else { return .init(route: .suspended, reason: "not_ready", limits: nil) }
            return .init(route: .generic, reason: "ready", limits: limits)
        }
    }
}
