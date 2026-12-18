import CryptoKit
import AmbulandoCore
import SwiftUI
import WebKit

struct PrivateSite: Identifiable {
    let scope: String
    let fileID: String
    var id: String { WorkspaceBoundary.digest([scope, fileID, MusterRelease.digest]) }
    var key: String { "PrivateSite." + id }
    var profile: UUID {
        let bytes = Array(SHA256.hash(data: Data(id.utf8)).prefix(16))
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    @MainActor func accessible(_ model: AppModel) -> Bool {
        guard model.siteScope == scope else { return false }
        #if DEBUG
        if model.fixture != nil, PrivateSiteFixture.enabled, model.selectedWorkspaceId == FixtureTower.studio {
            return model.navigation.value.channel(FixtureTower.generalChannel) != nil
        }
        #endif
        return model.navigation.value.channels(in: .home).contains { channel in
            channel.workspaceId == model.selectedWorkspaceId &&
            SHA256Hex.of(channel.scopeId + "|" + channel.id) ==
                "996bda40ad1070d74af6ed6b067be433baadabcf65032cba9279f166aa5764a6"
        }
    }

    @MainActor init?(_ model: AppModel, fileID: String) {
        guard MusterRelease.matches(fileID), let boundary = model.selectedWorkspaceBoundary, let scope = model.siteScope else { return nil }
        var approved = MusterRelease.approvedSource(boundary.origin, boundary.appNpub, boundary.workspaceId)
        #if DEBUG
        if model.fixture != nil, PrivateSiteFixture.enabled, boundary.workspaceId == FixtureTower.studio { approved = true }
        #endif
        guard approved else { return nil }
        self.scope = scope
        self.fileID = fileID
        guard accessible(model) else { return nil }
    }

    func accepts(_ file: FileRecord) -> Bool {
        MusterRelease.accepts(file, fileID: fileID)
    }
}

extension MusterRelease {
    static func mentionKind(_ kind: String, id: String, label: String) -> String {
        kind == "file" && label == "Install Muster" && matches(id) ? "private-site-install" : kind
    }

    // Hash routing identifiers so private record addresses stay out of the release catalogue.
    static func matches(_ fileID: String) -> Bool {
        SHA256Hex.of(fileID) == "feba5bb4c1850d0a4fe7a1023218e75c864540254643bf62353819ad7320ece9"
    }

    static func approvedSource(_ origin: String, _ app: String, _ workspace: String) -> Bool {
        SHA256Hex.of([origin, app, workspace].joined(separator: "|")) ==
            "103358e5c6ade0499c8ac6b5a9b28b7874bb3c267e2c20b45cc53debcd5c4f2a"
    }

    static func accepts(_ file: FileRecord, fileID: String) -> Bool {
        file.id == fileID && !file.archived && file.rowVersion == 1 &&
        file.sizeBytes == 14893 && file.sha256 == MusterRelease.digest &&
        SHA256Hex.of([file.scopeId ?? "", file.channelId, file.storageObjectId ?? ""].joined(separator: "|")) ==
            "0820cb4843aee92756855b6e1c87f9577fe067406c6c21359371b20a505ef639"
    }
}

extension AppModel {
    var installedPrivateSite: PrivateSite? {
        _ = publicSites.revision
        guard let scope = siteScope, let file = UserDefaults.standard.string(forKey: "Muster." + scope) else { return nil }
        return PrivateSite(self, fileID: file)
    }

    func removePrivateSite(_ site: PrivateSite) {
        guard site.scope == siteScope else { return }
        UserDefaults.standard.removeObject(forKey: "Muster." + site.scope)
        UserDefaults.standard.removeObject(forKey: site.key)
        publicSites.revision += 1
    }
}

private struct PrivateWebContent: NSViewRepresentable {
    let viewer: PrivateSiteViewer
    func makeNSView(context: Context) -> WKWebView { viewer.web }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

struct PrivateSiteSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let site: PrivateSite
    @State private var viewer: PrivateSiteViewer?
    @State private var loading = false
    @State private var error = false
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Muster").font(.title)
                Spacer()
                Button("Close") { dismiss() }.accessibilityIdentifier("apps.private.close").keyboardShortcut(.cancelAction)
            }
            if site.accessible(model) {
                if let viewer {
                    PrivateWebContent(viewer: viewer).frame(minWidth: 650, minHeight: 480)
                } else if loading {
                    ProgressView("Verifying Muster…")
                } else {
                    Text("Trust and install this private NSite in Apps?").font(.headline)
                    Text("This release checks File access at launch, then runs JavaScript offline. It can read files you choose and saves photos and notes on this Mac for this account. It has no access to your signer or the network.")
                    Text("Workspace \(model.selectedWorkspace?.label ?? "")\nAccount \(model.currentSigner ?? "")\nFile \(site.fileID) · Revision 1\nSHA-256 \(MusterRelease.digest)")
                        .font(.caption.monospaced()).textSelection(.enabled)
                    if error { Text("Couldn’t verify or open Muster. Check File access and your connection, then retry.").foregroundStyle(.red) }
                    Button(error ? "Verify and reinstall" : "Trust and install") { attempt += 1 }
                        .accessibilityIdentifier("apps.private.install")
                }
            }
        }
        .padding(20).frame(minWidth: 560, idealWidth: viewer == nil ? 580 : 860)
        .onDisappear {
            viewer?.web.stopLoading()
            viewer = nil
        }
        .onChange(of: site.accessible(model)) { _, allowed in
            if !allowed { viewer = nil; dismiss() }
        }
        .task(id: attempt) {
            let install = attempt > 0
            guard install || model.installedPrivateSite?.id == site.id else { return }
            let generation = model.publicSites.generation
            @MainActor func active() -> Bool {
                !Task.isCancelled && site.accessible(model) && generation == model.publicSites.generation
            }
            guard active() else { return }
            loading = true
            defer { loading = false }
            do {
                let zip: Data
                guard let sync = model.sync, let c = model.connection, let w = model.selectedWorkspace else { throw NSiteFailure.invalid }
                let file = try await sync.readFileRecord(c, w, fileId: site.fileID)
                guard active(), site.accepts(file) else { throw NSiteFailure.invalid }
                if install {
                    let url = try await model.fileForExport(file, in: w)
                    zip = try await Task.detached {
                        let handle = try FileHandle(forReadingFrom: url)
                        defer { try? handle.close() }
                        return try handle.read(upToCount: 14894) ?? Data()
                    }.value
                } else {
                    guard let saved = UserDefaults.standard.data(forKey: site.key) else { throw NSiteFailure.invalid }
                    zip = saved
                }
                guard active() else { return }
                let host = try await PrivateSiteViewer(zip: zip, profile: site.profile)
                guard active() else { return }
                if install {
                    UserDefaults.standard.set(zip, forKey: site.key)
                    UserDefaults.standard.set(site.fileID, forKey: "Muster." + site.scope)
                    model.publicSites.revision += 1
                }
                viewer = host
            } catch { self.error = true }
        }
    }
}

#if DEBUG
enum PrivateSiteFixture {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-AmbulandoMacPrivateSiteCheck") }
    static func data(_ key: String) throws -> Data {
        guard let path = ProcessInfo.processInfo.environment[key] else { throw NSiteFailure.invalid }
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }
    static func record() throws -> [String: Any] {
        guard let result = try JSONSerialization.jsonObject(with: data("AMBULANDO_SITE_ROW")) as? [String: Any],
              let row = result["file"] as? [String: Any] else { throw NSiteFailure.invalid }
        return row
    }
    static func handle(_ request: URLRequest) throws -> (Int, Any)? {
        guard enabled, let path = request.url?.path, path.contains("/files/") else { return nil }
        var row = try record()
        guard let id = row["id"] as? String, path.hasSuffix("/files/" + id) || path.hasSuffix("/files/" + id + "/object") else { return nil }
        row["workspace_id"] = FixtureTower.studio
        if path.hasSuffix("/object") {
            return (200, ["file": row, "object": ["encoding": "base64", "base64_data": try data("AMBULANDO_SITE_ZIP").base64EncodedString()]])
        }
        return (200, ["file": row])
    }
}

extension MacThreadRegression {
    static func privateSiteCheck(_ window: NSWindow, model: AppModel) async throws {
        let row = try PrivateSiteFixture.record()
        guard let metadata = try JSONSerialization.jsonObject(with: PrivateSiteFixture.data("AMBULANDO_SITE_ROW")) as? [String: Any],
              let identity = metadata["identity"] as? [String: Any], let app = identity["app_npub"] as? String,
              let workspace = row["workspace_id"] as? String else { throw Failure(description: "source metadata") }
        try require(MusterRelease.approvedSource("https://sb4.otherstuff.studio", app, workspace) &&
            !MusterRelease.approvedSource("https://other.invalid", app, workspace), "workspace and source pins")
        guard let id = row["id"] as? String, model.fixture != nil, let connection = model.connection,
              let site = PrivateSite(model, fileID: id) else { throw Failure(description: "isolated private site context") }
        model.removePrivateSite(site)
        defer { model.removePrivateSite(site) }
        try await exercisePrivateSite(window, model: model, connection: connection, site: site)
        for retry in 0...10 {
            do { try await WKWebsiteDataStore.remove(forIdentifier: site.profile); break }
            catch { if retry == 10 { throw error }; await settle() }
        }
        print("PRIVATE_SITE_PASS rendered thread dispatch, normal Files, consent, revision, installation, Apps and removal")
    }

    private static func exercisePrivateSite(_ window: NSWindow, model: AppModel, connection: ConnectionRecord, site: PrivateSite) async throws {
        let row = try PrivateSiteFixture.record()
        let id = site.fileID
        let file = try FileRecord(raw: JSONSerialization.data(withJSONObject: row))
        try require(site.accepts(file), "approved metadata")
        var stale = row
        stale["row_version"] = 2
        let changed = try FileRecord(raw: JSONSerialization.data(withJSONObject: stale))
        try require(!site.accepts(changed), "revision rejection")
        func rendered(_ label: String, _ file: String) throws -> (kind: String, id: String) {
            let token = "@[\(label)](mention:file:\(file))"
            guard let link = InlineText.attributed(MarkdownBlocks.inline(token)).runs.compactMap({ $0.link })
                .compactMap(RichLinks.mentionTarget).first else { throw Failure(description: "rendered File link") }
            return link
        }
        let ordinary = try rendered("Download Muster.zip", id)
        let unrelated = try rendered("Install Muster", FixtureTower.generalChannel)
        try require(ordinary.kind == "file" && unrelated.kind == "file", "ordinary File routing")
        let link = try rendered("Install Muster", id)
        let target = ChatTarget(connectionId: connection.id, workspaceId: FixtureTower.studio, channelId: FixtureTower.generalChannel)
        let state = MacThreadArtefacts()
        state.followMacMention(link.kind, id: link.id, target: target, model: model, open: OpenMentionAction { model.openRecord(kind: $0, id: $1) })
        await settle()
        guard let sheet = window.attachedSheet, state.tabs.isEmpty else { throw Failure(description: "native trust sheet") }
        try require(model.installedPrivateSite == nil, "no automatic trust")
        try press(sheet, "apps.private.install")
        for _ in 0..<100 where model.installedPrivateSite == nil { try await Task.sleep(for: .milliseconds(100)) }
        try require(model.installedPrivateSite?.id == site.id, "installed verified package")
        try press(sheet, "apps.private.close"); await settle()
        model.sidebarOpen = true; await settle()
        try press(window, "sidebar.apps"); await settle()
        try await waitFor(window, "apps.private.muster", "Muster card")
        try press(window, "apps.private.muster"); await settle()
        guard let reopened = window.attachedSheet else { throw Failure(description: "reopen") }
        func web(_ view: NSView?) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            return view?.subviews.lazy.compactMap { web($0) }.first
        }
        for _ in 0..<50 where web(reopened.contentView)?.title == nil { try await Task.sleep(for: .milliseconds(100)) }
        try require(web(reopened.contentView)?.title?.contains("Muster") == true, "reopened WebKit page")
        try press(reopened, "apps.private.close"); await settle()
        try press(window, "apps.manage"); await settle()
        guard let manage = window.attachedSheet else { throw Failure(description: "manage") }
        try press(manage, "apps.private.remove"); await settle()
        try require(model.installedPrivateSite == nil, "removed card")
    }
}
#endif
