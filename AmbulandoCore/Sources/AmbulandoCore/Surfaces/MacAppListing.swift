#if os(macOS)
import Foundation

extension PersonalWappRecord {
    static let hideKey = "ambulando_mac_hide_thumbnail"
    var listingMetadata: [String: Any] {
        let fields = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
        return fields?["metadata"] as? [String: Any] ?? [:]
    }
    public var hidesThumbnail: Bool { listingMetadata[Self.hideKey] as? Bool == true }
}

public struct AppListingDraft: Sendable, Equatable, Codable {
    public init(name: String, destination: String, detail: String = "", thumbnail: String = "") {
        self.name = name
        self.destination = destination
        self.detail = detail
        self.thumbnail = thumbnail
    }

    public var name, detail, destination, thumbnail: String
    public var clearThumbnail = false

    public init(_ row: PersonalWappRecord) {
        name = row.title
        detail = row.description ?? ""
        destination = row.launchURL ?? ""
        thumbnail = row.hidesThumbnail ? "" : row.iconURL ?? ""
    }

    public var normalizedDestination: String {
        let value = destination.trimmed
        if !value.contains("://"), let url = URL(string: "https://" + value), NSiteAddress.alias(url) != nil {
            return "https://" + value
        }
        return value
    }

    public var validationError: String? {
        if name.trimmed.isEmpty { return "Enter an app name." }
        guard let url = WebContentPolicy.launchURL(normalizedDestination), Self.valid(url, normalizedDestination) else {
            return "Enter an HTTPS destination without spaces or credentials."
        }
        if NSiteAddress.reserved(url), NSiteAddress.alias(url) == nil {
            return "Use an NSite address like https://inventory.ambulando without a path."
        }
        if !thumbnail.trimmed.isEmpty {
            guard let source = LauncherLogoSource(thumbnail) else { return "Choose a public HTTPS image URL." }
            if case .web(let url) = source, !Self.valid(url, thumbnail) { return "Check the thumbnail address." }
        }
        return nil
    }

    private static func valid(_ url: URL, _ input: String) -> Bool {
        URL(string: input.trimmed, encodingInvalidCharacters: false) != nil &&
        (1...65535).contains(url.port ?? 443) && !input.contains("\\")
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

public enum AppListingChange: Sendable {
    case edit(AppListingDraft), archive, restore, delete

    func body(for row: PersonalWappRecord) throws -> Data? {
        switch self {
        case .delete: return nil
        case .archive: return Data(#"{"status":"archived"}"#.utf8)
        case .restore: return Data(#"{"status":"active"}"#.utf8)
        case .edit(let draft):
            guard draft.validationError == nil else { throw TowerError.malformed("app address or name") }
            var patch: [String: Any] = [:]
            if draft.name.trimmed != row.title { patch["title"] = draft.name.trimmed }
            if draft.detail.trimmed != (row.description ?? "") { patch["description"] = draft.detail.trimmed }
            if draft.normalizedDestination != row.launchURL { patch["launch_url"] = draft.normalizedDestination }
            let icon = draft.thumbnail.trimmed
            if (icon.isEmpty && draft.clearThumbnail) || icon != (row.hidesThumbnail ? "" : row.iconURL ?? "") {
                patch["icon_url"] = icon
                // Tower may retain or infer an icon on clear. Suppress inherited logos on Mac too.
                if icon.isEmpty || row.hidesThumbnail {
                    var metadata = row.listingMetadata
                    metadata[PersonalWappRecord.hideKey] = icon.isEmpty ? true : nil
                    patch["metadata"] = metadata
                }
            }
            return try rawJSON(patch)
        }
    }
}

extension WorkspaceSync {
    /// Personal listings are server-authorized online operations. Merge only the acknowledged row.
    @discardableResult
    public func changeListing(_ change: AppListingChange, row: PersonalWappRecord,
                              connection: ConnectionRecord, workspace: WorkspaceRecord) async throws -> PersonalWappRecord {
        try Task.checkCancellation()
        guard workspace.id == row.workspaceId, row.rowVersion > 0,
              try await store.reader.connections().contains(where: {
                  $0.id == connection.id && $0.origin == connection.origin && $0.signerNpub == connection.signerNpub
              }),
              try await store.reader.workspaces(connectionId: connection.id).contains(where: {
                  $0.id == workspace.id && $0.appNpub == workspace.appNpub
              }),
              let current = try await store.reader.personalWapp(connectionId: connection.id, workspaceId: workspace.id, id: row.id),
              current == row else { throw TowerError.malformed("listing changed") }
        try await identity.requireSigner(npub: connection.signerNpub)
        let body = try change.body(for: row)
        let endpoint = try TowerAPI.base(workspace.id) + "/personal-wapps/" + row.id
        let tower = api(origin: try TowerOrigin(connection.origin))
        // No conditional PATCH on this route. Reject known stale drafts before writing.
        let latest = try await tower.client.request(path: endpoint, appNpub: workspace.appNpub)
        guard let remote = try tower.object(latest, "listing")["personal_wapp"] as? [String: Any],
              try PersonalWappRecord(raw: rawJSON(remote)).rowVersion == row.rowVersion,
              lowerUUID(remote["id"] as? String) == row.id,
              lowerUUID(remote["workspace_id"] as? String) == workspace.id else {
            throw TowerError.malformed("listing changed")
        }
        try Task.checkCancellation()
        try await identity.requireSigner(npub: connection.signerNpub)
        let data = try await tower.client.request(method: body == nil ? "DELETE" : "PATCH", path: endpoint,
                                                  appNpub: workspace.appNpub, jsonBody: body)
        let result = try tower.object(data, "listing")
        guard let item = result["personal_wapp"] as? [String: Any],
              body != nil || result["deleted"] as? Bool == true else { throw TowerError.malformed("listing") }
        var saved = try PersonalWappRecord(raw: rawJSON(item))
        let expected: String
        switch change {
        case .archive, .delete: expected = "archived"
        case .restore: expected = "active"
        case .edit(let draft):
            expected = row.status
            let icon = draft.thumbnail.trimmed
            let clearing = icon.isEmpty && (draft.clearThumbnail || !AppListingDraft(row).thumbnail.isEmpty)
            guard saved.title == draft.name.trimmed, (saved.description ?? "") == draft.detail.trimmed,
                  saved.launchURL == draft.normalizedDestination,
                  !clearing || saved.hidesThumbnail,
                  icon.isEmpty || (saved.iconURL == icon && !saved.hidesThumbnail) else {
                throw TowerError.malformed("listing fields")
            }
        }
        guard saved.workspaceId == row.workspaceId, saved.id == row.id, saved.status == expected,
              saved.rowVersion > row.rowVersion, (body == nil || saved.ownerNpub == row.ownerNpub) else {
            throw TowerError.malformed("listing acknowledgement")
        }
        try await identity.requireSigner(npub: connection.signerNpub)
        if case .delete = change {
            // DELETE returns an archived payload without deleted_at. Keep a local revision
            // tombstone outside both lists until the next complete server snapshot.
            var tombstone = item
            tombstone["status"] = "deleted"
            saved = try PersonalWappRecord(raw: rawJSON(tombstone))
        }
        try await store.writer.replacePersonalWapps(connectionId: connection.id, workspaceId: workspace.id, [saved], complete: false)
        return saved
    }
}

public extension IdentityService {
    /// Signs a Blossom kind-24242 upload authorization for an explicitly approved public thumbnail.
    func authorizeBlossomThumbnailUpload(sha256Hex: String, signer: String,
                                         server: String = "blossom.primal.net",
                                         content: String = "Upload app thumbnail",
                                         expiresAt: Int = Int(Date().timeIntervalSince1970) + 120) async throws -> NostrEvent {
        try Task.checkCancellation()
        guard let key = NostrKeys.publicKeyHex(npub: signer) else { throw IdentityError.signerMismatch }
        let tags = [["t", "upload"], ["x", sha256Hex], ["server", server], ["expiration", String(expiresAt)]]
        return try await signForBrowser(.init(kind: 24242, tags: tags, content: content),
                                        expectedPublicKey: key)
    }
}

/// Local presentation only. A target is an installed coordinate or a File identity,
/// never a mutable alias. No executable manifest or authority is serialized here.
public struct MacSiteListing: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let scope: String
    public private(set) var draft: AppListingDraft
    public private(set) var target: String?
    public private(set) var status = "active"

    public init(scope: String, siteID: String, name: String, host: String) {
        self.scope = scope
        id = siteID
        target = siteID
        draft = AppListingDraft(name: name, destination: "https://" + host)
    }

    public init(scope: String) {
        self.scope = scope
        id = "manual-" + UUID().uuidString
        draft = AppListingDraft(name: "", destination: "")
    }

    public func applying(_ change: AppListingChange, sites: [Self]) throws -> Self {
        guard status != "deleted" else { throw NSiteFailure.stale }
        var result = self
        switch change {
        case .archive: result.status = "archived"
        case .restore: result.status = "active"
        case .delete:
            result.status = "deleted"
            result.target = nil
            result.draft = AppListingDraft(name: "", destination: "")
        case .edit(let input):
            guard input.validationError == nil, let url = WebContentPolicy.launchURL(input.normalizedDestination) else {
                throw NSiteFailure.invalid
            }
            if let alias = NSiteAddress.alias(url) {
                let matches = sites.filter {
                    $0.scope == scope && $0.draft.destination == "https://" + alias + ".ambulando"
                }
                if let target, matches.contains(where: { $0.id == target }),
                   WebContentPolicy.launchURL(draft.destination).flatMap(NSiteAddress.alias) == alias {
                    result.target = target
                } else {
                    guard matches.count == 1 else { throw NSiteFailure.unavailable }
                    result.target = matches[0].id
                }
            } else {
                guard !NSiteAddress.reserved(url) else { throw NSiteFailure.invalid }
                result.target = nil
            }
            result.draft = AppListingDraft(name: input.name.trimmed, destination: input.normalizedDestination,
                                           detail: input.detail.trimmed, thumbnail: input.thumbnail.trimmed)
        }
        return result
    }
}

public struct MacSiteCatalog: Codable, Sendable {
    private var overrides: [String: MacSiteListing] = [:]
    public init() {}

    public func listings(scope: String, sites: [MacSiteListing]) -> [MacSiteListing] {
        let installed = sites.filter { $0.scope == scope }.map { overrides[$0.id] ?? $0 }
        let manual = overrides.values.filter { $0.id.hasPrefix("manual-") }.sorted { $0.id < $1.id }
        return (installed + manual).filter { $0.scope == scope && $0.status != "deleted" }
    }

    public mutating func change(_ change: AppListingChange, row: MacSiteListing, sites: [MacSiteListing]) throws {
        let current = overrides[row.id] ?? sites.first { $0.id == row.id && $0.scope == row.scope }
        guard current == row || (current == nil && row.id.hasPrefix("manual-") && row.draft.name.isEmpty)
        else { throw NSiteFailure.stale }
        overrides[row.id] = try row.applying(change, sites: sites)
    }
}
#endif
