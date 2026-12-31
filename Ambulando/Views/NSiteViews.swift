import AmbulandoCore
import SwiftUI

/// Consent for installing, updating or repairing a private NSite from its File.
/// Nothing changes until the user trusts the exact reviewed revision.
struct NSiteReviewSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let site: PrivateSite
    @State private var review: NSiteReview?
    @State private var changed = false
    @State private var latest = false
    @State private var failure: String?
    @State private var attempt = 0
    @State private var trusting: Task<Void, Never>?
    @State private var addCard = true

    private var heading: String {
        guard let review, let manifest = review.site.manifest else { return "Private NSite" }
        switch review.decision {
        case .install: return "Trust and install \(manifest.alias)?"
        case .update: return "Trust and update \(manifest.alias)?"
        case .repair: return "Repair \(manifest.alias)?"
        }
    }

    private var action: String {
        switch review?.decision {
        case .update: "Trust and update"
        case .repair: "Repair"
        default: "Trust and install"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(review?.site.manifest?.name ?? "Private NSite").font(.amb(.title2).weight(.semibold))
                    Spacer()
                    Button("Close") { trusting?.cancel(); dismiss() }
                        .accessibilityIdentifier("apps.private.close").keyboardShortcut(.cancelAction)
                }
                if changed {
                    Text("This File differs from the app added on your other device. Review the current version before installing.")
                    Button("Review latest version") { changed = false; latest = true; review = nil; attempt += 1 }
                        .accessibilityIdentifier("apps.private.latest")
                } else if let failure {
                    Text(failure).accessibilityIdentifier("apps.private.failure")
                    Button("Retry") { review = nil; self.failure = nil; attempt += 1 }
                        .accessibilityIdentifier("apps.private.retry")
                } else if let review, let manifest = review.site.manifest {
                    Text(heading).font(.amb(.headline))
                    if let previous = review.previous, review.decision == .update {
                        Text("Revision \(previous.revision) → \(review.site.revision ?? 0). Your installed version keeps working until the new version opens. Saved app data stays on this \(Device.name).")
                            .accessibilityIdentifier("apps.private.revisions")
                    }
                    Text("This app runs JavaScript and can read its saved data and files you choose. It can request signatures, your public key and self-encryption or decryption. Saved approvals can continue across verified updates by the same author with unchanged network access. Only install software you trust.")
                    access(manifest)
                    Text("Server \(model.selectedWorkspaceBoundary?.origin ?? "")\nWorkspace \(model.selectedWorkspace?.label ?? "")\nAccount \(model.currentSigner ?? "")\nFile \(site.fileID) · Revision \(review.site.revision ?? 0)\nSHA-256 \(review.site.digest ?? "")")
                        .font(.amb(.caption).monospaced()).textSelection(.enabled)
                    if review.decision == .install {
                        Toggle("Show in Apps", isOn: $addCard).accessibilityIdentifier("apps.private.addCard")
                    }
                    Button(action) { trust(review) }
                        .disabled(trusting != nil || model.nsiteOpening != nil)
                        .accessibilityIdentifier("apps.private.install")
                    if trusting != nil { ProgressView("Opening \(manifest.name)…") }
                } else {
                    ProgressView("Verifying File…")
                }
            }
            .padding(20)
        }
        #if os(macOS)
        .frame(width: 560)
        .frame(minHeight: 320)
        #endif
        .onChange(of: site.accessible(model)) { _, allowed in if !allowed { trusting?.cancel(); dismiss() } }
        .task(id: attempt) {
            do {
                let result = try await model.reviewNSite(site, latest: latest)
                if !Task.isCancelled { review = result }
            } catch NSiteFailure.stale where site.link != nil && !latest {
                if !Task.isCancelled { changed = true }
            } catch let rejection as NSiteUpdateRejection {
                if !Task.isCancelled { failure = rejection.message }
            } catch {
                if !Task.isCancelled { failure = "Couldn’t verify this package. Check File access, package format, alias conflicts and your connection." }
            }
        }
    }

    @ViewBuilder private func access(_ manifest: SiteManifest) -> some View {
        if manifest.origins.isEmpty { Text("Network access blocked") }
        else {
            #if os(iOS)
            let app = manifest.alias == "socialplan.ambulando" ? PrivateRowsPolicy.planner : PrivateRowsPolicy.dataApp
            Text("Allow signed " + manifest.name + " requests on " + PrivateRowsPolicy.server + " for data app " + app)
            #else
            Text("Allow sending data to these HTTPS origins").bold()
            Text(manifest.origins.joined(separator: "\n"))
                .font(.amb(.body).monospaced()).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            #endif
        }
    }

    private func trust(_ review: NSiteReview) {
        guard trusting == nil else { return }
        let card = addCard && review.decision == .install
        trusting = Task {
            defer { trusting = nil }
            do {
                try await model.trustNSite(review, addCard: card)
                dismiss()
            } catch NSiteFailure.stale {
                if !Task.isCancelled { failure = "This File changed during review. Review it again." }
            } catch let rejection as NSiteUpdateRejection {
                if !Task.isCancelled { failure = rejection.message }
            } catch {
                // The previous installation and its open tab are unchanged.
                if !Task.isCancelled { failure = "The new version didn’t open. Your installed version is unchanged." }
            }
        }
    }
}

/// App details, permissions and local management for one installation.
struct NSiteInfoSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let install: NSiteInstallation
    @State private var confirmUninstall = false

    var body: some View {
        let site = PrivateSite(installation: install)
        let permissions = model.browser.permissions(origin: site.permissionOrigin)
        NavigationStack {
            Form {
                Section("App") {
                    LabeledContent("Name", value: install.name)
                    LabeledContent("Address", value: install.alias)
                    LabeledContent("Installed", value: "Revision \(install.revision)")
                    if let next = install.updateAvailable { LabeledContent("Available", value: "Revision \(next)") }
                }
                Section("Source") {
                    LabeledContent("Server", value: model.selectedWorkspaceBoundary?.origin ?? "")
                    LabeledContent("Workspace", value: model.selectedWorkspace?.label ?? install.workspaceID)
                    LabeledContent("Account", value: model.currentSigner ?? "")
                    LabeledContent("File", value: install.fileID)
                    LabeledContent("Channel", value: install.channelID)
                    LabeledContent("SHA-256", value: install.sha256).textSelection(.enabled)
                }
                Section("Permissions") {
                    if install.origins.isEmpty { Text("Network access blocked") }
                    else { ForEach(install.origins, id: \.self) { Text($0).font(.amb(.caption).monospaced()) } }
                    if permissions.isEmpty { Text("No remembered key approvals").foregroundStyle(.secondary) }
                    ForEach(permissions, id: \.key) { permission in
                        HStack {
                            Text(permission.label)
                            Spacer()
                            Button("Revoke") { model.browser.revoke(grant: permission.key) }
                        }
                    }
                    if !permissions.isEmpty {
                        Button("Revoke all key approvals", role: .destructive) { model.browser.forget(origin: site.permissionOrigin) }
                            .accessibilityIdentifier("apps.private.revokeAll")
                    }
                }
                Section {
                    Button("Uninstall from this \(Device.name)", role: .destructive) { confirmUninstall = true }
                        .accessibilityIdentifier("apps.private.uninstall")
                } footer: {
                    Text("Removes the local copy and closes the app. Its saved data, the File and your Apps card are kept.")
                }
            }
            .navigationTitle(install.name)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog("Uninstall \(install.name)?", isPresented: $confirmUninstall) {
                Button("Uninstall", role: .destructive) {
                    model.uninstallNSite(site)
                    dismiss()
                }
            }
        }
        #if os(macOS)
        .frame(width: 520, height: 560)
        #endif
    }
}

/// Options for an Apps card whose source File is an installed private NSite.
struct NSiteCardMenu: View {
    @Environment(AppModel.self) private var model
    let install: NSiteInstallation

    var body: some View {
        let site = PrivateSite(installation: install)
        Button("Open", systemImage: "arrow.up.forward.app") { model.requestPrivateSite(site) }
        if let next = install.updateAvailable {
            Button("Update to v\(next)…", systemImage: "arrow.down.circle") { model.nsiteRequest = site }
                .accessibilityIdentifier("apps.private.update")
        } else {
            // Only checks. Without a newer revision there is nothing to review or re-approve.
            Button("Check for update", systemImage: "arrow.clockwise") { model.checkNSiteUpdate(install, force: true, report: true) }
                .accessibilityIdentifier("apps.private.check")
        }
        Button("Open source File", systemImage: "doc") { model.openNSiteSource(install) }
            .accessibilityIdentifier("apps.private.source")
        Button("App info and permissions", systemImage: "info.circle") { model.nsites.info = install }
            .accessibilityIdentifier("apps.private.info")
        Button("Uninstall from this \(Device.name)…", systemImage: "trash", role: .destructive) { model.nsites.uninstalling = install }
            .accessibilityIdentifier("apps.private.cardUninstall")
    }
}

/// File detail actions for a private NSite package on Mac and iPhone.
struct NSiteFileActions: View {
    @Environment(AppModel.self) private var model
    let file: FileRecord

    var body: some View {
        let offer = NSitePackageOffer.of(displayName: file.displayName, contentType: file.contentType)
        if offer != .none, model.isUnlocked, model.selectedWorkspace?.id == file.workspaceId,
           let candidate = PrivateSite(model, fileID: file.id), candidate.accepts(file) {
            let installed = model.nsiteInstallation(fileID: file.id)
            if let installed {
                Button { model.requestPrivateSite(PrivateSite(installation: installed)) } label: {
                    Label("Open \(installed.name)", systemImage: "arrow.up.forward.app")
                }
                .accessibilityIdentifier("file.openNSite")
                if installed.updateAvailable == nil {
                    Button { model.checkNSiteUpdate(installed, force: true, report: true) } label: {
                        Label("Check for update", systemImage: "arrow.clockwise")
                    }
                    .accessibilityIdentifier("file.checkNSite")
                }
            }
            if let installed, let next = installed.updateAvailable {
                Button { review(PrivateSite(installation: installed)) } label: {
                    Label("Review update to revision \(next)", systemImage: "lock.app")
                }
                .accessibilityIdentifier("file.reviewNSite")
            } else if installed == nil, offer == .install || reviewsLegacy {
                Button { review(candidate) } label: {
                    Label(offer == .install ? "Install NSite" : "Review NSite", systemImage: "lock.app")
                }
                .accessibilityIdentifier("file.reviewNSite")
            }
        }
    }

    /// A legacy `.zip` keeps its ordinary actions. Mac has always offered a secondary review;
    /// iPhone offers it only for a ZIP already listed as a private app in this workspace.
    private var reviewsLegacy: Bool {
        #if os(macOS)
        true
        #else
        model.linkedPrivateSites.contains { $0.fileID == file.id.lowercased() }
        #endif
    }

    private func review(_ site: PrivateSite) {
        var source = site
        source.channel = file.channelId
        source.sourceScope = file.scopeId
        model.nsiteRequest = source
    }
}

extension View {
    /// Presents NSite consent and app details for this scene.
    func nsiteSheets(_ model: AppModel) -> some View {
        sheet(item: Binding(get: { model.nsiteRequest }, set: { model.nsiteRequest = $0 })) {
            NSiteReviewSheet(site: $0).environment(model)
        }
        .sheet(item: Binding(get: { model.nsites.info }, set: { model.nsites.info = $0 })) {
            NSiteInfoSheet(install: $0).environment(model)
        }
        .confirmationDialog(model.nsites.uninstalling.map { "Uninstall \($0.name)?" } ?? "Uninstall?",
                            isPresented: Binding(get: { model.nsites.uninstalling != nil }, set: { if !$0 { model.nsites.uninstalling = nil } }),
                            presenting: model.nsites.uninstalling) { install in
            Button("Uninstall", role: .destructive) {
                model.nsites.uninstalling = nil
                model.uninstallNSite(PrivateSite(installation: install))
            }
            .accessibilityIdentifier("apps.private.confirmUninstall")
        } message: { _ in
            Text("Removes the local copy and closes the app. Its saved data, the File and your Apps card are kept.")
        }
    }
}
