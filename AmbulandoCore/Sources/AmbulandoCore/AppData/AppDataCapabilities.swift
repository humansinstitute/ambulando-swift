import CryptoKit
import Foundation

/// The full resource boundary a generic decision belongs to: Tower origin, signer, application namespace and workspace.
/// Two workspaces that differ only by workspace id (an original and its copy) are two boundaries; so are two Towers.
public struct AppDataBoundary: Hashable, Sendable {
    public let origin: String
    public let signerNpub: String
    public let appNpub: String
    public let workspaceId: String

    public init(origin: TowerOrigin, signerNpub: String, appNpub: String, workspaceId: String) {
        self.origin = origin.description; self.signerNpub = signerNpub; self.appNpub = appNpub; self.workspaceId = workspaceId.lowercased()
    }

    /// Length-delimited digest, like the store boundary: no delimiter trick can make two boundaries collide.
    public var id: String {
        var data = Data("ambulando.appdata.boundary.v1".utf8)
        for part in [origin, signerNpub, appNpub, workspaceId] { var n = UInt32(part.utf8.count).bigEndian; data.append(Data(bytes: &n, count: 4)); data.append(Data(part.utf8)) }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// How one family of one boundary is read and written right now.
public enum AppDataRoute: Sendable, Equatable {
    /// The existing typed Flight Deck PG routes. The only route a Tower that was never opted in can have.
    case typed
    /// NStack App Data v5 rows.
    case generic
    /// The workspace was generic and stopped advertising the family. Cached data stays readable; no write goes to either store,
    /// so a typed write can never fork a family whose authority is generic.
    case suspended
}

/// Which Tower origins may be asked about generic App Data at all. Home stays typed because it is simply absent here.
public final class AppDataOptIn: @unchecked Sendable {
    public static let defaultsKey = "AmbulandoAppDataOrigins"
    public static let launchArgument = "-AmbulandoAppDataOrigin"
    private let lock = NSLock()
    private var origins: Set<String>
    private let defaults: UserDefaults?

    public init(defaults: UserDefaults? = .standard, arguments: [String] = ProcessInfo.processInfo.arguments) {
        self.defaults = defaults
        var set = Set((defaults?.stringArray(forKey: Self.defaultsKey) ?? []).compactMap { try? TowerOrigin($0).description })
        for (i, a) in arguments.enumerated() where a == Self.launchArgument && i + 1 < arguments.count { if let o = try? TowerOrigin(arguments[i + 1]) { set.insert(o.description) } }
        origins = set
    }

    public func allows(_ origin: TowerOrigin) -> Bool { lock.withLock { origins.contains(origin.description) } }

    public func enable(_ origin: TowerOrigin) { lock.withLock { origins.insert(origin.description); defaults?.set(origins.sorted(), forKey: Self.defaultsKey) } }

    public func disable(_ origin: TowerOrigin) { lock.withLock { origins.remove(origin.description); defaults?.set(origins.sorted(), forKey: Self.defaultsKey) } }

    public var enabled: [String] { lock.withLock { origins.sorted() } }
}

/// Durable record that a family has served generically for a boundary. It outlives the process so a later outage or manifest loss
/// suspends the family instead of silently routing writes back to a typed table that is no longer authoritative.
public protocol AppDataMemory: Sendable {
    func generic(_ boundary: AppDataBoundary) -> Set<AppDataFamily>
    func remember(_ boundary: AppDataBoundary, _ families: Set<AppDataFamily>)
}

public final class InMemoryAppDataMemory: AppDataMemory, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Set<AppDataFamily>] = [:]
    public init() {}
    public func generic(_ boundary: AppDataBoundary) -> Set<AppDataFamily> { lock.withLock { values[boundary.id] ?? [] } }
    public func remember(_ boundary: AppDataBoundary, _ families: Set<AppDataFamily>) { lock.withLock { values[boundary.id] = families } }
}

public final class DefaultsAppDataMemory: AppDataMemory, @unchecked Sendable {
    private let defaults: UserDefaults
    private let prefix = "AmbulandoAppDataGeneric."
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public func generic(_ boundary: AppDataBoundary) -> Set<AppDataFamily> {
        Set((defaults.stringArray(forKey: prefix + boundary.id) ?? []).compactMap(AppDataFamily.init(rawValue:)))
    }
    public func remember(_ boundary: AppDataBoundary, _ families: Set<AppDataFamily>) { defaults.set(families.map(\.rawValue).sorted(), forKey: prefix + boundary.id) }
}

/// Per-boundary, per-family capability negotiation. A family is generic only if (1) its Tower origin was explicitly opted in and
/// (2) that workspace answers the family's table. Everything else is typed. Results are never shared across boundaries.
public actor AppDataCapabilities {
    public static let shared = AppDataCapabilities(optIn: AppDataOptIn(), memory: DefaultsAppDataMemory())

    struct Entry { var route: AppDataRoute; var checkedAt: Date }

    public nonisolated let optIn: AppDataOptIn
    private let memory: AppDataMemory
    private let now: @Sendable () -> Date
    private let freshFor: TimeInterval
    private let retryAfterUnknown: TimeInterval
    private var entries: [String: [AppDataFamily: Entry]] = [:]
    private var probing: [String: Task<AppDataRoute, Never>] = [:]
    public private(set) var probes: [String: Int] = [:]

    public init(optIn: AppDataOptIn, memory: AppDataMemory, freshFor: TimeInterval = 600, retryAfterUnknown: TimeInterval = 30, now: @escaping @Sendable () -> Date = { Date() }) {
        self.optIn = optIn; self.memory = memory; self.freshFor = freshFor; self.retryAfterUnknown = retryAfterUnknown; self.now = now
    }

    /// The route for one family. A boundary whose origin is not opted in answers `.typed` without any request.
    public func route(_ family: AppDataFamily, boundary: AppDataBoundary, client: TowerClient) async -> AppDataRoute {
        guard let origin = try? TowerOrigin(boundary.origin), optIn.allows(origin), origin == client.origin else { return .typed }
        let cached = entries[boundary.id]?[family]
        if let cached, now().timeIntervalSince(cached.checkedAt) < freshFor { return cached.route }
        let key = boundary.id + "/" + family.rawValue
        if let task = probing[key] { return await task.value }
        let task = Task<AppDataRoute, Never> { [self] in
            guard let context = try? AppDataContext(workspaceId: boundary.workspaceId, appNpub: boundary.appNpub) else { return .typed }
            let result = await AppDataClient(client: client, context: context).probe(family)
            return await settle(family, boundary: boundary, result: result)
        }
        probing[key] = task
        let route = await task.value
        probing[key] = nil
        return route
    }

    private func settle(_ family: AppDataFamily, boundary: AppDataBoundary, result: AppDataClient.Probe) -> AppDataRoute {
        probes[boundary.id + "/" + family.rawValue, default: 0] += 1
        var known = memory.generic(boundary)
        let previous = entries[boundary.id]?[family]?.route
        let route: AppDataRoute
        var checked = now()
        switch result {
        case .available:
            route = .generic
            if !known.contains(family) { known.insert(family); memory.remember(boundary, known) }
        case .absent:
            route = known.contains(family) ? .suspended : .typed
        case .unknown:
            // Proves nothing: keep whatever was decided, retry soon, and never promote or demote on a transient failure.
            route = previous ?? (known.contains(family) ? .suspended : .typed)
            checked = now().addingTimeInterval(retryAfterUnknown - freshFor)
        }
        entries[boundary.id, default: [:]][family] = Entry(route: route, checkedAt: checked)
        return route
    }

    /// The routes decided so far for a boundary (cached facts only; asking never sends a request).
    public func summary(_ boundary: AppDataBoundary) -> [AppDataFamily: AppDataRoute] { (entries[boundary.id] ?? [:]).mapValues(\.route) }

    /// Drops every decision of a boundary (disconnect, access loss). Durable "was generic" memory is kept on purpose.
    public func forget(_ boundary: AppDataBoundary) { entries[boundary.id] = nil }

    public func forgetAll() { entries = [:] }

    /// Marks a boundary's family suspended when a live request proves the namespace went away mid-session.
    public func suspend(_ family: AppDataFamily, boundary: AppDataBoundary) {
        guard memory.generic(boundary).contains(family) else { return }
        entries[boundary.id, default: [:]][family] = Entry(route: .suspended, checkedAt: now())
    }
}
