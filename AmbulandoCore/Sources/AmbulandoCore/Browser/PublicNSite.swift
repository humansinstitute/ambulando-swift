import Foundation

/// Reserved `*.ambulando` addresses never resolve on the web. They open only local installations.
public enum NSiteAddress {
    #if os(macOS)
    public static let recovery = "This address stays on this Mac. Open Apps → Manage apps → Add public site to verify its signed manifest."
    #else
    public static let recovery = "This address opens only a private app installed from its File in this workspace."
    #endif

    public static func reserved(_ url: URL) -> Bool {
        guard let host = url.host(percentEncoded: false)?.lowercased() else { return false }
        let folded = host.replacingOccurrences(of: "。", with: ".")
            .replacingOccurrences(of: "．", with: ".").replacingOccurrences(of: "｡", with: ".")
        let name = folded.trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines).union(.controlCharacters))
        return name == "ambulando" || name.hasSuffix(".ambulando")
    }

    public static func alias(_ url: URL) -> String? {
        guard reserved(url), url.host(percentEncoded: true)?.contains("%") == false, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil, url.query == nil, url.fragment == nil, ["", "/"].contains(url.path),
              let host = url.host?.lowercased(), host.hasSuffix(".ambulando") else { return nil }
        let label = String(host.dropLast(".ambulando".count))
        return valid(label) ? label : nil
    }

    static func valid(_ label: String) -> Bool {
        (1...13).contains(label.utf8.count) && !label.hasSuffix("-") &&
        label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }
}

#if os(macOS)

public enum NSiteFailure: Error { case invalid, stale, unavailable }

/// Only public, static manifests. Never infer an app grant from a site signature.
public struct PublicNSite: Sendable, Identifiable {
    public let scope: String
    public let event: NostrEvent
    public let site: String?
    public let files: [String: String]
    public var alias: String { site ?? "root" }
    public var id: String { WorkspaceBoundary.digest([scope, event.pubkey, String(event.kind), site ?? ""]) }

    public init(event: NostrEvent, scope: String, now: Int = Int(Date().timeIntervalSince1970)) throws {
        guard !scope.isEmpty, event.created_at > 0, event.created_at <= now,
              event.tags.count <= 1024, Self.digest(event.pubkey), SignatureVerifier.verify(event)
        else { throw NSiteFailure.invalid }
        let expiry = event.tags.filter { $0.first == "expiration" }
        if !expiry.isEmpty {
            guard expiry.count == 1, expiry[0].count == 2, let deadline = Int(expiry[0][1]), deadline > now
            else { throw NSiteFailure.stale }
        }
        let names = event.tags.filter { $0.first == "d" }
        switch event.kind {
        case 15128 where names.isEmpty: site = nil
        case 35128 where names.count == 1 && names[0].count == 2 && NSiteAddress.valid(names[0][1]):
            site = names[0][1]
        default: throw NSiteFailure.invalid
        }
        var paths = [String: String]()
        for tag in event.tags where tag.first == "path" {
            guard tag.count == 3, Self.digest(tag[2]), Self.safePath(tag[1]), paths[tag[1]] == nil
            else { throw NSiteFailure.invalid }
            paths[tag[1]] = tag[2]
        }
        guard paths["/index.html"] != nil, paths.count <= 512 else { throw NSiteFailure.invalid }
        let aggregates = event.tags.filter { $0.first == "x" }
        let lines = paths.map { "\($0.value) \($0.key)\n" }.sorted().joined()
        guard aggregates.isEmpty || aggregates == [["x", SHA256Hex.of(lines), "aggregate"]]
        else { throw NSiteFailure.invalid }
        self.scope = scope
        self.event = event
        files = paths
    }

    private static func digest(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func safePath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.utf8.count <= 512,
              path.range(of: "^/[A-Za-z0-9_./-]+$", options: .regularExpression) != nil,
              !path.contains("\n"), !path.contains("\r") else { return false }
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        return parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." } &&
            !(path as NSString).pathExtension.isEmpty
    }
}

public actor PublicSiteStore {
    public typealias Fetch = @Sendable (String) async throws -> Data
    private let root: URL
    public init(root: URL) { self.root = root }

    private func directory(_ scope: String) -> URL {
        root.appendingPathComponent(SHA256Hex.of(scope), isDirectory: true)
    }

    private func manifest(_ site: PublicNSite) -> URL {
        directory(site.scope).appendingPathComponent(site.id + ".json")
    }

    private func read(_ url: URL, scope: String, historical: Bool = false) throws -> PublicNSite {
        let event = try JSONDecoder().decode(NostrEvent.self, from: Data(contentsOf: url))
        // Historical comparison authenticates the coordinate at issuance, never for launch.
        let site = try PublicNSite(event: event, scope: scope,
                                   now: historical ? event.created_at : Int(Date().timeIntervalSince1970))
        guard manifest(site).standardizedFileURL.path == url.standardizedFileURL.path else { throw NSiteFailure.invalid }
        return site
    }

    public func list(scope: String) -> [PublicNSite] {
        let urls = try? FileManager.default.contentsOfDirectory(at: directory(scope), includingPropertiesForKeys: nil)
        return (urls ?? []).filter { $0.pathExtension == "json" }.compactMap { try? read($0, scope: scope) }
            .sorted { $0.id < $1.id }
    }

    private func blob(_ site: PublicNSite, _ hash: String) -> URL {
        directory(site.scope).appendingPathComponent(site.id, isDirectory: true).appendingPathComponent(hash)
    }

    private func checkVersion(_ site: PublicNSite) throws {
        if FileManager.default.fileExists(atPath: manifest(site).path) {
            let old = try read(manifest(site), scope: site.scope, historical: true)
            if old.event.id == site.event.id { return }
            guard old.event.created_at < site.event.created_at else { throw NSiteFailure.stale }
        }
        // A new event must be recent. Repairing the identical, unexpired pin remains possible.
        guard site.event.created_at >= Int(Date().timeIntervalSince1970) - 30 * 86400 else { throw NSiteFailure.stale }
    }

    public func install(_ site: PublicNSite,
                        startup: @Sendable ([String: Data]) async throws -> Void = { _ in },
                        fetch: Fetch) async throws {
        _ = try PublicNSite(event: site.event, scope: site.scope)
        try checkVersion(site)
        try FileManager.default.createDirectory(at: directory(site.scope).appendingPathComponent(site.id),
                                                withIntermediateDirectories: true)
        var total = 0
        let groups = Dictionary(grouping: site.files.values, by: { $0 })
        for hash in groups.keys.sorted() {
            let copies = groups[hash]?.count ?? 1
            try Task.checkCancellation()
            let url = blob(site, hash)
            if let bytes = try? Data(contentsOf: url), bytes.count <= 8_388_608, SHA256Hex.of(bytes) == hash {
                total += bytes.count * copies
            } else {
                let bytes = try await fetch(hash)
                guard SHA256Hex.of(bytes) == hash, bytes.count <= 8_388_608 else { throw NSiteFailure.invalid }
                try bytes.write(to: url, options: .atomic)
                total += bytes.count * copies
            }
            guard total <= 33_554_432 else { throw NSiteFailure.invalid }
        }
        let staged = try verifiedFiles(site)
        try await startup(staged)
        try Task.checkCancellation()
        _ = try PublicNSite(event: site.event, scope: site.scope)
        try checkVersion(site) // actor may have accepted a newer version during download
        try JSONEncoder().encode(site.event).write(to: manifest(site), options: .atomic)
    }

    public func assets(_ site: PublicNSite) throws -> [String: Data] {
        guard try read(manifest(site), scope: site.scope).event.id == site.event.id else { throw NSiteFailure.stale }
        return try verifiedFiles(site)
    }

    public func active(_ site: PublicNSite) -> Bool {
        (try? read(manifest(site), scope: site.scope).event.id) == site.event.id
    }

    private func verifiedFiles(_ site: PublicNSite) throws -> [String: Data] {
        var result = [String: Data]()
        var size = 0
        for (path, hash) in site.files {
            let bytes = try Data(contentsOf: blob(site, hash))
            size += bytes.count
            guard size <= 33_554_432, SHA256Hex.of(bytes) == hash else { throw NSiteFailure.invalid }
            result[path] = bytes
        }
        return result
    }
}
#endif
