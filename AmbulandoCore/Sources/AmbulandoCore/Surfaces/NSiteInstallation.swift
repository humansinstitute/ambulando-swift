import Foundation

/// How a File presents itself as a private NSite package. The name or type is an
/// intent signal only: trust always comes from the authorized File metadata, its
/// SHA-256 and the strict package parser.
public enum NSitePackageOffer: Equatable, Sendable {
    /// `.nsite` (or the Ambulando NSite type): offer installation as the primary action.
    case install
    /// A legacy `.zip`: ordinary ZIP actions stay primary; review as an NSite is secondary.
    case legacy
    case none

    public static let contentType = "application/vnd.ambulando.nsite+zip"

    public static func of(displayName: String, contentType: String?) -> Self {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let type = contentType?.split(separator: ";").first.map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        // Pickers and browsers often upload `.nsite` as application/octet-stream.
        if name.hasSuffix(".nsite") && name.count > 6 { return .install }
        if type == Self.contentType { return .install }
        if name.hasSuffix(".zip") && name.count > 4 { return .legacy }
        return .none
    }
}

/// One verified local installation of a private NSite File in one workspace boundary.
/// Identity is (boundary, File ID). The alias is display and launch metadata only.
public struct NSiteInstallation: Codable, Equatable, Sendable, Identifiable {
    public var scope: String
    public var workspaceID: String
    public var fileID: String
    public var channelID: String
    public var sourceScopeID: String?
    public var name: String
    public var alias: String
    public var origins: [String]
    public var revision: Int
    public var sha256: String
    public var sizeBytes: Int
    public var objectID: String?
    public var versionID: String?
    /// Nil only for installations made before per-install nonces existed.
    public var installationNonce: UUID?
    /// Only new installations with a verified version author can opt into continuing trust.
    public var versionAuthor: String?
    public var permissionNonce: UUID?

    public func canContinuePermissions(from old: Self) -> Bool {
        revision > old.revision && scope == old.scope && workspaceID == old.workspaceID &&
        fileID == old.fileID && channelID == old.channelID && sourceScopeID == old.sourceScopeID &&
        alias == old.alias && Set(origins) == Set(old.origins) && old.permissionNonce != nil &&
        versionAuthor != nil && versionAuthor == old.versionAuthor
    }

    public var installedAt: Date
    /// The newest verified File revision seen by a background check, if newer than `revision`.
    public var latestRevision: Int?
    public var latestSHA256: String?

    public var id: String { scope + "/" + fileID }

    public init(scope: String, workspaceID: String, fileID: String, channelID: String, sourceScopeID: String?,
                name: String, alias: String, origins: [String], revision: Int, sha256: String, sizeBytes: Int,
                objectID: String?, versionID: String?, installationNonce: UUID?, installedAt: Date = Date()) {
        self.scope = scope
        self.workspaceID = workspaceID.lowercased()
        self.fileID = fileID.lowercased()
        self.channelID = channelID.lowercased()
        self.sourceScopeID = sourceScopeID?.lowercased()
        self.name = name
        self.alias = alias
        self.origins = origins
        self.revision = revision
        self.sha256 = sha256.lowercased()
        self.sizeBytes = sizeBytes
        self.objectID = objectID?.lowercased()
        self.versionID = versionID?.lowercased()
        self.installationNonce = installationNonce
        self.installedAt = installedAt
    }

    /// The same trusted release. Status fields such as an available update are ignored.
    public func sameRelease(_ other: NSiteInstallation) -> Bool {
        scope == other.scope && fileID == other.fileID && revision == other.revision && sha256 == other.sha256 &&
            sizeBytes == other.sizeBytes && installationNonce == other.installationNonce && alias == other.alias
    }

    /// A newer verified revision is known but not yet trusted.
    public var updateAvailable: Int? {
        guard let latestRevision, latestRevision > revision else { return nil }
        return latestRevision
    }

    /// Card subtitle: alias, installed revision and any pending update.
    public var cardSubtitle: String {
        var text = alias + " · v" + String(revision)
        if let next = updateAvailable { text += " · Update available v" + String(next) }
        return text
    }
}

public enum NSiteUpdateDecision: Equatable, Sendable { case install, update, repair }

public enum NSiteUpdateRejection: Error, Equatable, Sendable {
    /// Older than the installed or previously trusted revision.
    case rollback
    /// Same revision with different bytes.
    case substitution
    /// Different workspace, File, channel or source scope.
    case continuity
    /// A release must keep the alias of the installed File.
    case aliasChanged
    /// Another File in this boundary already uses the alias.
    case aliasTaken
    /// Stored bytes do not match the recorded size or SHA-256.
    case corrupt
}

/// The highest trusted revision for a File. Retained after uninstall so that a
/// reinstall cannot silently downgrade or substitute an earlier release.
public struct NSiteHighWater: Codable, Equatable, Sendable {
    public let revision: Int
    public let sha256: String
}

public enum NSiteUpdatePolicy {
    public static func decide(existing: NSiteInstallation?, highWater: NSiteHighWater?,
                              others: [NSiteInstallation], candidate: NSiteInstallation) throws -> NSiteUpdateDecision {
        if others.contains(where: { $0.fileID != candidate.fileID && $0.alias == candidate.alias }) {
            throw NSiteUpdateRejection.aliasTaken
        }
        if let mark = highWater {
            if candidate.revision < mark.revision { throw NSiteUpdateRejection.rollback }
            if candidate.revision == mark.revision && candidate.sha256 != mark.sha256 { throw NSiteUpdateRejection.substitution }
        }
        guard let existing else { return .install }
        guard existing.scope == candidate.scope, existing.workspaceID == candidate.workspaceID,
              existing.fileID == candidate.fileID, existing.channelID == candidate.channelID,
              existing.sourceScopeID == nil || candidate.sourceScopeID == nil || existing.sourceScopeID == candidate.sourceScopeID
        else { throw NSiteUpdateRejection.continuity }
        guard existing.alias == candidate.alias else { throw NSiteUpdateRejection.aliasChanged }
        if candidate.revision < existing.revision { throw NSiteUpdateRejection.rollback }
        if candidate.revision == existing.revision {
            guard candidate.sha256 == existing.sha256 else { throw NSiteUpdateRejection.substitution }
            return .repair
        }
        return .update
    }
}

/// Device-local, file-backed installations partitioned by workspace boundary.
/// Each boundary directory holds an atomically replaced index and one archive per
/// installed release. Nothing here is synchronized or published.
public actor NSiteInstallStore {
    private struct Index: Codable {
        var schema = 1
        var installs: [NSiteInstallation] = []
        var highWater: [String: NSiteHighWater] = [:]
    }

    private let root: URL

    public init(root: URL) {
        self.root = root.appendingPathComponent("PrivateNSites", isDirectory: true)
    }

    private func directory(_ scope: String) throws -> URL {
        guard scope.wholeMatch(of: /[0-9a-f]{64}/) != nil else { throw NSiteUpdateRejection.continuity }
        return root.appendingPathComponent(scope, isDirectory: true)
    }

    private func indexURL(_ scope: String) throws -> URL {
        try directory(scope).appendingPathComponent("index.json")
    }

    private func archiveURL(_ install: NSiteInstallation) throws -> URL {
        guard UUID(uuidString: install.fileID) != nil, install.sha256.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw NSiteUpdateRejection.corrupt
        }
        return try directory(install.scope).appendingPathComponent(install.fileID + "-" + install.sha256 + ".nsite")
    }

    private func read(_ scope: String) throws -> Index {
        let url = try indexURL(scope)
        guard FileManager.default.fileExists(atPath: url.path) else { return Index() }
        let index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: url))
        guard index.schema == 1 else { throw NSiteUpdateRejection.corrupt }
        return index
    }

    private func write(_ index: Index, scope: String) throws {
        let dir = try directory(scope)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(index)
        #if os(iOS)
        try data.write(to: try indexURL(scope), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: try indexURL(scope), options: .atomic)
        #endif
    }

    public func installs(scope: String) throws -> [NSiteInstallation] {
        try read(scope).installs.filter { $0.scope == scope }
    }

    public func highWater(scope: String, fileID: String) throws -> NSiteHighWater? {
        try read(scope).highWater[fileID.lowercased()]
    }

    /// Verified bytes for an installation. Missing or changed bytes fail closed.
    public func archive(_ install: NSiteInstallation) throws -> Data {
        guard try read(install.scope).installs.contains(where: { $0.sameRelease(install) }) else { throw NSiteUpdateRejection.continuity }
        let data = try Data(contentsOf: try archiveURL(install))
        guard data.count == install.sizeBytes, SHA256Hex.of(data) == install.sha256 else { throw NSiteUpdateRejection.corrupt }
        return data
    }

    /// Check a candidate without changing anything.
    public func evaluate(_ candidate: NSiteInstallation) throws -> NSiteUpdateDecision {
        let index = try read(candidate.scope)
        return try NSiteUpdatePolicy.decide(existing: index.installs.first { $0.fileID == candidate.fileID },
                                            highWater: index.highWater[candidate.fileID], others: index.installs,
                                            candidate: candidate)
    }

    /// Atomically replace an installation. The new archive is written first; the previous
    /// archive is deleted only after the index points at the new release.
    @discardableResult
    public func commit(_ candidate: NSiteInstallation, archive: Data, replacing expected: NSiteInstallation? = nil) throws -> NSiteUpdateDecision {
        guard archive.count == candidate.sizeBytes, SHA256Hex.of(archive) == candidate.sha256 else {
            throw NSiteUpdateRejection.corrupt
        }
        var index = try read(candidate.scope)
        let previous = index.installs.first { $0.fileID == candidate.fileID }
        if let expected, previous?.sameRelease(expected) != true || previous?.permissionNonce != expected.permissionNonce {
            throw NSiteUpdateRejection.continuity
        }
        let decision = try NSiteUpdatePolicy.decide(existing: previous, highWater: index.highWater[candidate.fileID],
                                                    others: index.installs, candidate: candidate)
        let dir = try directory(candidate.scope)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = try archiveURL(candidate)
        #if os(iOS)
        try archive.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try archive.write(to: target, options: .atomic)
        #endif
        var next = candidate
        next.latestRevision = nil
        next.latestSHA256 = nil
        if let previous, let latest = previous.latestRevision, latest > candidate.revision {
            next.latestRevision = latest
            next.latestSHA256 = previous.latestSHA256
        }
        index.installs.removeAll { $0.fileID == candidate.fileID }
        index.installs.append(next)
        index.installs.sort { $0.fileID < $1.fileID }
        let mark = index.highWater[candidate.fileID]
        if mark == nil || candidate.revision > mark!.revision {
            index.highWater[candidate.fileID] = NSiteHighWater(revision: candidate.revision, sha256: candidate.sha256)
        }
        try write(index, scope: candidate.scope)
        if let previous, let old = try? archiveURL(previous), old != target {
            try? FileManager.default.removeItem(at: old)
        }
        return decision
    }

    /// Record the result of a background check. Never changes trusted bytes.
    public func noteLatest(scope: String, fileID: String, revision: Int, sha256: String) throws -> NSiteInstallation? {
        var index = try read(scope)
        guard let i = index.installs.firstIndex(where: { $0.fileID == fileID.lowercased() }) else { return nil }
        var install = index.installs[i]
        if revision > install.revision {
            guard install.latestRevision != revision || install.latestSHA256 != sha256 else { return install }
            install.latestRevision = revision
            install.latestSHA256 = sha256.lowercased()
        } else {
            guard install.latestRevision != nil else { return install }
            install.latestRevision = nil
            install.latestSHA256 = nil
        }
        index.installs[i] = install
        try write(index, scope: scope)
        return install
    }

    /// Remove the local installation and its bytes. The trusted high-water mark is kept.
    @discardableResult
    public func uninstall(scope: String, fileID: String) throws -> NSiteInstallation? {
        var index = try read(scope)
        guard let install = index.installs.first(where: { $0.fileID == fileID.lowercased() }) else { return nil }
        index.installs.removeAll { $0.fileID == install.fileID }
        try write(index, scope: scope)
        try? FileManager.default.removeItem(at: archiveURL(install))
        return install
    }
}

/// The canonical Apps card for an installed private NSite is the File it came from.
public enum NSiteAppCard {
    public static func entry(workspaceID: String, fileID: String, name: String) throws -> PersonalApp {
        try PersonalApp.make(kind: "file", ref: workspaceID.lowercased() + "/" + fileID.lowercased(), name: name)
    }

    /// The File ID of a `file:` card in this workspace, if any.
    public static func fileID(of app: PersonalApp, workspaceID: String) -> String? {
        let prefix = workspaceID.lowercased() + "/"
        guard app.definition.kind == "file", app.definition.ref.hasPrefix(prefix) else { return nil }
        return String(app.definition.ref.dropFirst(prefix.count))
    }
}

extension PersonalAppStore {
    /// Explicit installation consent adds the File card once, or restores a removed card.
    /// Existing active or archived choices are left unchanged.
    public func addInstalled(_ app: PersonalApp, replacing old: Snapshot) throws -> Snapshot {
        var entries = old.entries
        if let i = entries.firstIndex(where: { $0.id == app.id }) {
            guard entries[i].state == .removed else { return old }
            entries[i].state = .active
            return try edit(entries, replacing: old, readd: app.id)
        }
        var card = app
        card.order = min((entries.map(\.order).max() ?? -1) + 1, 9007199254740991)
        entries.append(card)
        return try edit(entries, replacing: old)
    }
}
