#if os(iOS) || PRIVATE_UPDATE_CHECK
import AmbulandoCore
import Foundation

// A unique cache forces the signed export route even for an unchanged digest.
// Keep the regular transfer queue, cached copies and website profile untouched.
func freshPhonePackage(_ sync: WorkspaceSync, _ connection: ConnectionRecord,
                       _ workspace: WorkspaceRecord, file: FileRecord) async throws -> Data {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = try await sync.fileForExport(connection, workspace, file: file, cache: FileCache(root: root))
    try Task.checkCancellation()
    guard url.path.hasPrefix(root.path + "/") else { throw CocoaError(.fileReadCorruptFile) }
    return try readPhonePackage(url, file: file)
}

private func readPhonePackage(_ url: URL, file: FileRecord) throws -> Data {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let bytes = try handle.read(upToCount: 8_388_609) ?? Data()
    guard bytes.count == file.sizeBytes else { throw CocoaError(.fileReadCorruptFile) }
    return bytes
}
#endif

#if os(iOS)
import SwiftUI
import WebKit

extension AppModel {
    var siteScope: String? {
        guard isUnlocked, canRead, !navigation.value.accessLost, let boundary = selectedWorkspaceBoundary,
              currentSigner == boundary.signerNpub, enabledWorkspaceEntries.contains(where: { $0.boundary == boundary }) else { return nil }
        return boundary.id
    }

    func refreshPrivateSites(_ entry: EnabledWorkspaceEntry, replacePending: Bool = false) {
        guard isUnlocked, entry.enabled, let runtime = entry.runtime, runtime.writeActivity.isEnabled,
              currentSigner == entry.boundary.signerNpub else { return }
        let scope = entry.boundary.id
        let workspace = entry.boundary.workspaceId
        let sync = runtime.sync
        Task {
            await loadNSites(scope)
            await sync.refreshPrivateSiteLinks(replacePending: replacePending, installed: { [weak self, weak entry] in
                guard let self, let entry, entry.enabled, self.isUnlocked, self.currentSigner == entry.boundary.signerNpub else { return [] }
                return (self.nsites.installs[scope] ?? []).map { install in
                    PrivateSiteLink(workspace: workspace, file: install.fileID, channel: install.channelID,
                                    title: install.name, alias: install.alias, sha256: install.sha256,
                                    revision: install.revision, version: install.versionID)
                }
            }) { [weak self, weak entry] links in
                guard let self, let entry, entry.enabled, self.isUnlocked, self.currentSigner == entry.boundary.signerNpub,
                      self.enabledWorkspaceEntries.contains(where: { $0 === entry }) else { return }
                if self.phonePrivateLinks[scope] != links { self.phonePrivateLinks[scope] = links }
            }
        }
    }
}

/// Private apps linked from another device that are not installed on this phone.
/// Installed apps appear as their File card in the Apps grid.
struct PhonePrivateApps: View {
    let model: AppModel
    let scope: String
    let active: Bool
    @State private var hidden = Set<String>()

    private var sites: [PrivateSite] {
        guard model.siteScope == scope else { return [] }
        return (model.phonePrivateLinks[scope] ?? []).compactMap { link in
            guard model.nsiteInstallation(fileID: link.file_id) == nil, var site = PrivateSite(model, fileID: link.file_id),
                  SiteManifest(version: 1, name: link.title, alias: link.alias, origins: []).valid else { return nil }
            site.link = link
            site.channel = link.channel_id
            return site.accessible(model) ? site : nil
        }
    }

    var body: some View {
        if !sites.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Available private apps").font(.headline)
                ForEach(sites) { site in
                    if let link = site.link, !hidden.contains(site.id) {
                        HStack {
                            Button {
                                if active { model.nsiteRequest = site }
                            } label: {
                                Label {
                                    VStack(alignment: .leading) {
                                        Text(link.title)
                                        Text("\(link.alias) · Install to open offline").font(.caption).foregroundStyle(.secondary)
                                    }
                                } icon: { Image(systemName: "lock.app") }.font(.headline)
                            }
                            .accessibilityIdentifier("apps.private.download." + site.fileID)
                            Spacer()
                            Menu {
                                Button("Review and install", systemImage: "arrow.down.circle") { if active { model.nsiteRequest = site } }
                                Button("Hide on this phone") {
                                    UserDefaults.standard.set(true, forKey: site.hiddenKey)
                                    hidden.insert(site.id)
                                }
                            } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
                            .accessibilityLabel("Options for \(link.title)")
                        }
                    }
                }
                if !hidden.isEmpty {
                    Button("Restore hidden private apps") {
                        for site in sites { UserDefaults.standard.removeObject(forKey: site.hiddenKey) }
                        hidden.removeAll()
                    }
                }
            }
            .onChange(of: sites, initial: true) { _, _ in
                hidden = Set(sites.filter { UserDefaults.standard.bool(forKey: $0.hiddenKey) }.map(\.id))
            }
            .disabled(!active)
        }
    }
}
#endif
