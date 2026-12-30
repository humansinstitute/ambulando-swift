import CryptoKit
import AmbulandoCore
import SwiftUI
import WebKit
#if os(iOS)
enum NSiteFailure: Error { case invalid, stale }
#endif

struct PrivateSite: Identifiable, Codable, Equatable, Sendable {
    let scope: String
    let fileID: String
    var manifest: SiteManifest?
    var revision: Int?
    var digest: String?
    var objectID: String?
    var channel: String?
    var sourceScope: String?
    var link: PrivateSiteLink?
    var versionID: String?
    var hiddenKey: String { "HiddenPrivateSite." + id }
    var installationNonce: UUID?
    var permissionNonce: UUID?
    var versionAuthor: String?
    var permissionOrigin: String {
        if let permissionNonce, let versionAuthor {
            let token = WorkspaceBoundary.digest([id, permissionNonce.uuidString, versionAuthor])
            return "local://" + (manifest?.alias ?? "") + "/continuing/" + token
        }
        let version = WorkspaceBoundary.digest([id, installationNonce?.uuidString ?? "legacy",
                                                objectID ?? "", String(revision ?? 0), digest ?? ""])
        return "local://" + (manifest?.alias ?? "") + "/" + version
    }
    // The original profile seed is part of the installed storage contract.
    var id: String { WorkspaceBoundary.digest([scope, fileID, MusterRelease.matches(fileID) ? MusterRelease.digest : "private-v1"]) }
    var key: String { "PrivateSite." + id }
    var profile: UUID {
        let seed = MusterRelease.matches(fileID) && digest != MusterRelease.digest ? id + ".manifest" : id
        let bytes = Array(SHA256.hash(data: Data(seed.utf8)).prefix(16))
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    @MainActor func accessible(_ model: AppModel) -> Bool {
        guard model.siteScope == scope else { return false }
        #if os(macOS) && DEBUG
        if model.fixture != nil, PrivateSiteFixture.enabled, model.selectedWorkspaceId == FixtureTower.studio {
            return model.navigation.value.channel(FixtureTower.generalChannel) != nil
        }
        #endif
        guard let channel else { return manifest == nil }
        guard let row = model.navigation.value.channel(channel) else { return false }
        return row.workspaceId == model.selectedWorkspaceId && (sourceScope == nil || sourceScope == row.scopeId)
    }

    @MainActor init?(_ model: AppModel, fileID: String) {
        guard UUID(uuidString: fileID) != nil, let scope = model.siteScope else { return nil }
        self.scope = scope
        self.fileID = fileID
    }

    func accepts(_ file: FileRecord) -> Bool {
        file.id == fileID && !file.archived && file.storageObjectId != nil &&
        file.rowVersion > 0 && (1...8_388_608).contains(file.sizeBytes ?? 0) && file.sha256?.count == 64 &&
        (try? JSONSerialization.jsonObject(with: file.raw) as? [String:Any]).map {
            ($0["deleted_at"] as? String) == nil && ($0["record_state"] as? String) != "deleted"
        } == true
    }

    static func version(_ file: FileRecord) -> String? {
        guard let row = try? JSONSerialization.jsonObject(with: file.raw) as? [String: Any],
              let value = row["current_version_id"] as? String ?? (row["current_version"] as? [String: Any])?["id"] as? String,
              UUID(uuidString: value) != nil else { return nil }
        return value.lowercased()
    }

    static func author(_ file: FileRecord) -> String? {
        guard let row = try? JSONSerialization.jsonObject(with: file.raw) as? [String: Any],
              let version = row["current_version"] as? [String: Any],
              let id = version["id"] as? String, id.lowercased() == Self.version(file),
              let author = version["created_by_actor_npub"] as? String,
              NostrKeys.publicKeyHex(npub: author) != nil else { return nil }
        return author
    }

    func checkSource(_ file: FileRecord, latest: Bool) throws {
        guard channel == nil || channel == file.channelId else { throw NSiteFailure.invalid }
        guard let link, !latest else { return }
        guard link.workspace_id == file.workspaceId, link.file_id == file.id,
              link.channel_id == file.channelId else { throw NSiteFailure.invalid }
        guard link.sha256 == file.sha256, link.revision == file.rowVersion,
              link.version_id == nil || link.version_id == Self.version(file) else { throw NSiteFailure.stale }
    }

    func verified(_ file: FileRecord, package: PrivatePackage) throws -> Self {
        guard accepts(file), file.sha256 == package.digest else { throw NSiteFailure.invalid }
        var copy = self
        copy.link = nil
        if manifest == nil || versionID != nil { copy.versionID = Self.version(file) }
        copy.versionAuthor = Self.author(file)
        copy.permissionNonce = nil
        copy.manifest = package.manifest
        copy.revision = file.rowVersion
        copy.digest = package.digest
        copy.objectID = file.storageObjectId
        copy.channel = file.channelId
        copy.sourceScope = file.scopeId
        return copy
    }

    static func mentionKind(_ kind: String, id: String, label: String) -> String {
        kind == "file" && label.hasPrefix("Install ") && UUID(uuidString: id) != nil ? "private-site-install" : kind
    }
}

extension MusterRelease {
    static func matches(_ fileID: String) -> Bool {
        SHA256Hex.of(fileID) == "feba5bb4c1850d0a4fe7a1023218e75c864540254643bf62353819ad7320ece9"
    }
}
