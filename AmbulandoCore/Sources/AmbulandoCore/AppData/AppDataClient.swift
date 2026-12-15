import Foundation

/// What one planned write came to.
public enum AppDataWriteOutcome: Sendable, Equatable {
    /// `row` is nil when the receipt replayed but the row is no longer readable by this actor.
    case committed(row: AppDataRow?, replayed: Bool)
    /// CAS failed. `current` is the visible row (nil when absent or unreadable); nothing was written.
    case conflict(currentRowVersion: String, current: AppDataRow?)
    /// A unique constraint refused the insert (another row already owns this natural key).
    case constraintViolation
    case failed(status: Int, code: String?, retryable: Bool)
}

/// What a recovery pass (`sync`) produced. `snapshot == true` means the rows are the complete set and replace the cache.
public struct AppDataSyncResult: Sendable, Equatable {
    public var upserts: [AppDataRow] = []
    public var deletes: [AppDataRow] = []
    public var cursor: String
    public var snapshot: Bool
    public var unknownTables: [String] = []
}

/// Signed App Data v5 client for one workspace and one Tower connection. It owns request execution and paging; the caller owns
/// persistence of cursors and caches (always inside the same full boundary as the connection).
public struct AppDataClient: Sendable {
    public static let maxPages = 500
    public let client: TowerClient
    public let context: AppDataContext

    public init(client: TowerClient, context: AppDataContext) { self.client = client; self.context = context }

    /// Every v5 request of a release-2 workspace carries the profile header, retries and cursor recovery included; release 1 sends none.
    func send(_ request: AppDataRequest, profile: AppDataProfile? = nil) async throws -> (status: Int, body: Data) {
        try await client.exchange(method: request.method, path: request.path, appNpub: nil, jsonBody: request.body,
                                  appDataManifestVersion: (profile ?? context.profile).headerValue)
    }

    // MARK: Reads

    public func read(_ family: AppDataFamily, key: String) async throws -> AppDataRow? {
        let r = try await send(try AppDataTransport.read(context, family, key: key))
        return try AppDataTransport.parseRead(family, status: r.status, body: r.body)
    }

    /// One bounded query page. Stale cursors surface as `.resetRequired`.
    public func queryPage(_ family: AppDataFamily, where filters: [AppDataTransport.Filter] = [], after: String? = nil, limit: Int = 200) async throws -> AppDataPage {
        let r = try await send(try AppDataTransport.query(context, family, where: filters, after: after, limit: limit))
        return try AppDataTransport.parseQuery(family, status: r.status, body: r.body)
    }

    /// Every visible row of a family through keyset pages. Nothing is trimmed: a runaway list throws instead of truncating.
    /// A cursor invalidated mid-read (manifest or epoch moved) restarts the read once from the beginning.
    public func readAll(_ family: AppDataFamily, where filters: [AppDataTransport.Filter] = []) async throws -> (upserts: [AppDataRow], deletes: [AppDataRow]) {
        for attempt in 0..<2 {
            var upserts: [String: AppDataRow] = [:], deletes: [String: AppDataRow] = [:]
            var after: String?, seen = Set<String>(), pages = 0
            do {
                repeat {
                    pages += 1
                    guard pages <= Self.maxPages else { throw TowerError.listLimitReached(family.table) }
                    let page = try await queryPage(family, where: filters, after: after)
                    for row in page.upserts { upserts[Self.identity(row)] = row; deletes[Self.identity(row)] = nil }
                    for row in page.deletes { deletes[Self.identity(row)] = row; upserts[Self.identity(row)] = nil }
                    after = page.hasMore ? page.after : nil
                    if let after { guard seen.insert(after).inserted else { throw AppDataError.malformed("query cursor repeated") } }
                } while after != nil
                return (Array(upserts.values), Array(deletes.values))
            } catch AppDataError.resetRequired where attempt == 0 { continue }
        }
        throw AppDataError.resetRequired("query restarted twice")
    }

    /// Rows are addressed by owner and id; an id alone is never an identity on an actor-keyed table.
    public static func identity(_ row: AppDataRow) -> String { "\(row.owner ?? "")/\(row.id)" }

    // MARK: Recovery

    /// Snapshot, then delta, until the server reports no more. With no cursor a bounded snapshot starts: the complete row set
    /// arrives only when its last page has, so a half-read snapshot never replaces a cache. `snapshot_limit` (413) and
    /// `snapshot_quota` (429) are thrown, never worked around by trimming; callers fall back to `readAll`.
    public func sync(cursor: String?) async throws -> AppDataSyncResult {
        var upserts: [String: AppDataRow] = [:], deletes: [String: AppDataRow] = [:]
        var unknown = Set<String>(), current = cursor, wasSnapshot = cursor == nil, seen = Set<String>(), pages = 0
        while true {
            pages += 1
            guard pages <= Self.maxPages else { throw TowerError.listLimitReached("app data sync") }
            let r = try await send(try AppDataTransport.sync(context, cursor: current))
            switch try AppDataTransport.parseSync(status: r.status, body: r.body) {
            case .reset(let access): throw AppDataError.resetRequired("access_changed \(access ?? "")")
            case .page(let page):
                if pages == 1 { wasSnapshot = page.phase == "snapshot" }
                for row in page.upserts { upserts[Self.identity(row)] = row; deletes[Self.identity(row)] = nil }
                for row in page.deletes { deletes[Self.identity(row)] = row; upserts[Self.identity(row)] = nil }
                unknown.formUnion(page.unknownTables)
                guard let next = page.cursor else { throw AppDataError.malformed("sync cursor") }
                if !page.hasMore {
                    return AppDataSyncResult(upserts: Array(upserts.values), deletes: Array(deletes.values), cursor: next, snapshot: wasSnapshot, unknownTables: unknown.sorted())
                }
                guard seen.insert(next).inserted else { throw AppDataError.malformed("sync cursor repeated") }
                current = next
            }
        }
    }

    // MARK: Writes

    /// Sends one planned write. Idempotent by client mutation id: resending the same plan after an ambiguous failure replays its
    /// receipt instead of applying twice, and a reused id with a different body is a hard 409 (`mutation_id_reused`).
    public func write(_ plan: AppDataPlan) async throws -> AppDataWriteOutcome {
        let request = try AppDataTransport.mutation(context, family: plan.family, key: plan.key, mutationId: plan.mutationId, plan.operation)
        let r = try await send(request)
        switch try AppDataTransport.parseMutation(plan.family, status: r.status, body: r.body) {
        case .committed(_, let replayed, let row): return .committed(row: row, replayed: replayed)
        case .conflict(let version, let current): return .conflict(currentRowVersion: version, current: current)
        case .constraintViolation: return .constraintViolation
        case .failed(let status, let code, let retryable): return .failed(status: status, code: code, retryable: retryable)
        }
    }

    /// An atomic multi-row write: every operation commits under one receipt, or none does (CAS conflict names the failing index).
    public func batch(mutationId: String, _ plans: [AppDataPlan]) async throws -> AppDataTransport.BatchResult {
        let request = try AppDataTransport.batch(context, mutationId: mutationId, ops: plans.map(AppDataTransport.BatchOp.init))
        let r = try await send(request)
        return try AppDataTransport.parseBatch(status: r.status, body: r.body)
    }

    // MARK: Capabilities

    /// The workspace's own capability statement, negotiated. The unversioned (legacy profile) statement is asked first, as every installed
    /// client does. Only a server that proves a selectable profile is ready behind it (verified legacy read profile, a storage manifest
    /// this build's explicit compatibility matrix lists, and the `manifest_read_profiles_v1` feature) is then asked for that profile with its header, and that answer stands: an unverified,
    /// unknown or failed answer to the opt-in is returned as it is and suspends, never quietly downgraded. The one exception is the
    /// explicit 409 `unsupported_read_profile`, which keeps the legacy answer. It carries no row data and is never cached beyond the
    /// negotiation layer. A transport failure is reported as an error status, never as "not installed".
    public func capabilities() async -> AppDataCapabilityStatus {
        do { return try await client.withTypedScope { await negotiateCapabilities() } }
        catch { return .error(status: 0, code: "stale_scope") }
    }

    private func negotiateCapabilities() async -> AppDataCapabilityStatus {
        let legacy = await probeCapabilities(profile: .v52)
        guard case .status(_, let version, let sha, _, _, _, let verified, let storage, let features, let storageSha) = legacy,
              AppDataRelease.profile(version: version, sha256: sha) == .v52, verified == true,
              features.contains(AppDataRelease.negotiationFeature),
              let selectable = AppDataCompatibility.selectableProfile(storage: storage, storageSha: storageSha) else { return legacy }
        let newest = await probeCapabilities(profile: selectable)
        if case .error(409, "unsupported_read_profile") = newest { return legacy }
        if case .status(let slug, let read, let digest, _, _, _, let verified, let selectedStorage, _, let selectedSHA) = newest {
            guard slug == AppDataRelease.appSlug, AppDataRelease.profile(version: read, sha256: digest) == selectable,
                  verified == true, selectedStorage == storage, selectedSHA == storageSha else {
                return .error(status: 0, code: "profile_changed")
            }
        }
        return newest
    }

    private func probeCapabilities(profile: AppDataProfile) async -> AppDataCapabilityStatus {
        do {
            let r = try await send(AppDataTransport.capabilities(context), profile: profile)
            return AppDataCapabilityStatus.parse(status: r.status, body: r.body)
        } catch is CancellationError { return .error(status: 0, code: "cancelled") }
        catch { return .error(status: 0, code: "transport") }
    }
}
