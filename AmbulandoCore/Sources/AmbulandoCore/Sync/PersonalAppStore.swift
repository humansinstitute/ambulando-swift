import Foundation

/// One atomic snapshot and outbox per service and owner, independent of workspace focus.
public actor PersonalAppStore {
    public struct Snapshot: Codable, Sendable, Equatable {
        var base: PersonalLibrary
        public fileprivate(set) var entries: [PersonalApp]
        var operation: UUID?
        var readding = Set<String>()
        var conflict: PersonalLibrary?
        var migrated = Set<String>()
        public fileprivate(set) var suggestions = [PersonalApp]()
        public var pending: Bool { operation != nil }
        public var review: [PersonalApp]? { conflict?.entries }
    }

    private let db: SQLiteConnection
    private let remote: PersonalAppSync
    private let engine: SyncEngine
    private let scope: String

    public init(connection: ConnectionRecord, sync: WorkspaceSync, root: URL = URL.applicationSupportDirectory) throws {
        guard let hex = NostrKeys.publicKeyHex(npub:connection.signerNpub) else { throw LibraryFailure.invalid }
        let origin = try TowerOrigin(connection.origin)
        remote = try PersonalAppSync(origin:origin,hex:hex,identity:sync.identity,transport:sync.transport)
        engine = sync.engine
        scope = SHA256Hex.of(origin.description + "/" + connection.signerNpub + "/" + PersonalAppSync.namespace)
        let directory = root.appendingPathComponent("PersonalApps",isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        db = try SQLiteConnection(path:directory.appendingPathComponent(scope + ".sqlite").path,readOnly:false)
        try db.execute("CREATE TABLE IF NOT EXISTS library (slot INTEGER PRIMARY KEY CHECK(slot=1), snapshot BLOB NOT NULL)")
    }

    public func cached() throws -> Snapshot {
        let statement = try db.prepare("SELECT snapshot FROM library WHERE slot=1")
        guard try statement.step() else { return Snapshot(base:remote.document("0","",[]),entries:[]) }
        let snapshot = try JSONDecoder().decode(Snapshot.self,from:statement.blob(0))
        let base = snapshot.base
        guard base == remote.document(base.revision,base.op_id,base.entries) else { throw LibraryFailure.invalid }
        return snapshot
    }

    private func commit(_ next: Snapshot, replacing old: Snapshot) throws -> Snapshot {
        try Task.checkCancellation()
        return try db.transaction {
            guard try cached() == old else { throw LibraryFailure.invalid }
            let bytes = try JSONEncoder().encode(next)
            try db.prepare("INSERT OR REPLACE INTO library(slot,snapshot) VALUES(1,?)").run([.blob(bytes)])
            return next
        }
    }

    public func edit(_ entries: [PersonalApp], replacing old: Snapshot, readd: String? = nil) throws -> Snapshot {
        guard old.conflict == nil else { throw LibraryFailure.invalid }
        try remote.document("0","",entries).validate()
        var next = old
        let updated = Dictionary(uniqueKeysWithValues:entries.map { ($0.id,$0) })
        for previous in old.entries {
            guard let replacement = updated[previous.id] else { throw LibraryFailure.invalid }
            if previous.state == .removed && replacement != previous {
                guard previous.id == readd else { throw LibraryFailure.invalid }
                next.readding.insert(previous.id)
            }
        }
        next.entries = entries.sorted { ($0.order,$0.id) < ($1.order,$1.id) }
        next.operation = UUID()
        return try commit(next,replacing:old)
    }

    /// Only verified installations and personal pins belong here. Offers stay in discovery.
    /// Project the same missing entries while offline as after a successful account read.
    public nonisolated static func missingInstallations(_ installed: [PersonalApp], in entries: [PersonalApp]) -> [PersonalApp] {
        var seen = Set(entries.map(\.id))
        var links = Set<String>()
        for entry in entries where ["web","nsite"].contains(entry.definition.kind) {
            links.insert(entry.definition.ref)
            if let destination = entry.overrides["destination"] ?? nil { links.insert(destination) }
        }
        var result = [PersonalApp]()
        var order = entries.map(\.order).max() ?? -1
        for var item in installed where ["nsite","napplet","file"].contains(item.definition.kind) {
            guard item.state != .removed, seen.insert(item.id).inserted else { continue }
            if item.definition.kind == "nsite", !links.insert(item.definition.ref).inserted { continue }
            order = min(order + 1, 9007199254740991)
            item.order = order
            result.append(item)
        }
        return result
    }

    public func migrate(_ candidates: [PersonalApp], replacing old: Snapshot) throws -> Snapshot {
        guard old.conflict == nil, old.operation == nil else { return old }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var next = old
        var fresh = [PersonalApp]()
        // Earlier clients could record a fingerprint without retaining the installation.
        // Existing IDs (including tombstones) always win, even if source metadata changed.
        let installs = Self.missingInstallations(candidates, in: old.entries + old.suggestions)
        fresh.append(contentsOf: installs)
        for entry in candidates where !["nsite","napplet","file"].contains(entry.definition.kind) {
            let key = SHA256Hex.of(try encoder.encode(entry))
            if next.migrated.insert(key).inserted { fresh.append(entry) }
        }
        guard !fresh.isEmpty else { return old }
        let result = try old.base.migrate(fresh.map { (.explicit,$0) })
        next.suggestions.append(contentsOf:result.review)
        if result.entries != old.entries {
            next.entries = result.entries
            next.operation = UUID()
        }
        return try commit(next,replacing:old)
    }

    public func review(_ candidate: PersonalApp, use: Bool, replacing old: Snapshot) throws -> Snapshot {
        guard old.conflict == nil, old.suggestions.contains(candidate) else { throw LibraryFailure.invalid }
        var next = old
        next.suggestions.removeAll { $0 == candidate }
        if use {
            try candidate.validate()
            if let i = next.entries.firstIndex(where:{ $0.id == candidate.id }) {
                guard next.entries[i].state != .removed else { throw LibraryFailure.invalid }
                next.entries[i] = candidate
            } else { next.entries.append(candidate) }
            next.entries.sort { ($0.order,$0.id) < ($1.order,$1.id) }
            next.operation = UUID()
        }
        return try commit(next,replacing:old)
    }

    public func reconcile(_ old: Snapshot, keeping ids: Set<String>) throws -> Snapshot {
        guard let latest = old.conflict else { throw LibraryFailure.invalid }
        var next = old
        next.base = latest
        next.conflict = nil
        next.entries = latest.entries
        next.operation = nil
        next.readding = []
        for entry in old.entries where ids.contains(entry.id) {
            if let i = next.entries.firstIndex(where:{ $0.id == entry.id }) {
                guard next.entries[i].state != .removed else { throw LibraryFailure.invalid }
                next.entries[i] = entry
            } else { next.entries.append(entry) }
            next.operation = UUID()
        }
        next.entries.sort { ($0.order,$0.id) < ($1.order,$1.id) }
        return try commit(next,replacing:old)
    }

    public func acceptRemote(_ old: Snapshot) throws -> Snapshot {
        try reconcile(old,keeping:[])
    }

    public func refresh() async throws -> Snapshot {
        let old = try cached()
        guard old.conflict == nil else { return old }
        let result: PersonalAppSync.Result = try await engine.perform("personal-apps:" + scope,priority:.background) { [remote] in
            if let op = old.operation {
                return try await remote.save(base:old.base,entries:old.entries,operation:op,readding:old.readding)
            }
            return .saved(try await remote.read())
        }
        var next = old
        switch result {
        case .review(let latest):
            guard let n = UInt64(latest.revision), let previous = UInt64(old.base.revision),
                  n > previous || latest == old.base,
                  Set(old.base.entries.map(\.id)).isSubset(of:Set(latest.entries.map(\.id))) else { throw LibraryFailure.invalid }
            next.conflict = latest
        case .saved(let latest):
            guard let n = UInt64(latest.revision), let previous = UInt64(old.base.revision),
                  n > previous || latest == old.base,
                  Set(old.base.entries.map(\.id)).isSubset(of:Set(latest.entries.map(\.id))) else { throw LibraryFailure.invalid }
            next.base = latest
            next.entries = latest.entries.sorted { ($0.order,$0.id) < ($1.order,$1.id) }
            next.operation = nil
            next.readding = []
        }
        if old == next { return try cached() }
        return try commit(next,replacing:old)
    }
}
