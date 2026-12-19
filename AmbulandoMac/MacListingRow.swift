import AmbulandoCore
import AmbulandoLocalAgent
import SwiftUI
import UniformTypeIdentifiers

struct MacListingRow<Label: View>: View {
    @Environment(AppModel.self) private var model
    let row: ManagedListing
    let workspace: WorkspaceRecord
    let store: LocalStore
    @ViewBuilder let label: () -> Label
    @State private var editing: ManagedListing?
    @State private var deleting = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                label().buttonStyle(.plain)
                Spacer()
                if row.status == "active" {
                    Button("Edit…") { editing = row }
                        .accessibilityIdentifier("listing.edit.\(row.id)")
                    Button("Archive") { submit(.archive) }
                        .accessibilityIdentifier("listing.archive.\(row.id)")
                } else {
                    Button("Restore") { submit(.restore) }
                        .accessibilityIdentifier("listing.restore.\(row.id)")
                }
                Button("Delete…", role: .destructive) { deleting = true }
                    .accessibilityIdentifier("listing.delete.\(row.id)")
                if busy { ProgressView().controlSize(.small) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(busy)
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
        }
        .alert("Delete “\(row.draft.name)”?", isPresented: $deleting) {
            Button("Cancel", role: .cancel) {}
            Button("Delete listing", role: .destructive) { submit(.delete) }
        } message: {
            Text("Only this listing will be removed. You can’t restore it from Archived. The hosted app, images, installations and permissions will stay unchanged.")
        }
        .sheet(item: $editing) { original in
            ListingEditor(row: original, workspace: workspace, store: store)
        }
    }

    private func submit(_ change: AppListingChange) {
        guard !busy, let context = model.listingContext(workspace, store) else {
            error = "Unlock this workspace and try again."
            return
        }
        busy = true
        error = nil
        guard case .web(let original) = row else {
            defer { busy = false }
            if case .local(let site) = row {
                do { try model.updateSiteRow(site, change) }
                catch { self.error = "Listing changed. Reopen Manage apps and try again." }
            }
            return
        }
        Task {
            defer { busy = false }
            do {
                try await context.sync.changeListing(change, row: original, connection: context.connection, workspace: workspace)
            } catch {
                self.error = "Change not confirmed. Check your connection and access, then refresh before retrying."
                await context.sync.refreshToolbox(context.connection, workspace, force: true)
            }
        }
    }
}

private extension AppModel {
    func listingContext(_ workspace: WorkspaceRecord, _ store: LocalStore) -> (sync: WorkspaceSync, connection: ConnectionRecord)? {
        guard isUnlocked, canRead, !navigation.value.accessLost, selectedWorkspaceBoundary != nil,
              selectedWorkspace?.id == workspace.id, selectedWorkspace?.appNpub == workspace.appNpub,
              let sync, sync.store === store, let connection else { return nil }
        return (sync, connection)
    }
}

struct ListingEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let row: ManagedListing
    let workspace: WorkspaceRecord
    let store: LocalStore
    @State private var draft: AppListingDraft
    @State private var choosing = false
    @State private var file: URL?
    @State private var publishing = false
    @State private var upload: Task<Void, Never>?
    @State private var saving = false
    @State private var failure: String?
    @State private var uploaded = false

    init(row: ManagedListing, workspace: WorkspaceRecord, store: LocalStore) {
        self.row = row
        self.workspace = workspace
        self.store = store
        _draft = State(initialValue: row.draft)
    }

    private var preview: [LauncherLogoSource] {
        if case .web(let web) = row, draft.thumbnail == row.draft.thumbnail && !draft.clearThumbnail { return web.logoCandidates }
        return LauncherLogoSource(draft.thumbnail).map { [$0] } ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(row.draft.name.isEmpty ? "Add site" : "Edit app").font(.title2.bold())
            Form {
                TextField("Name", text: $draft.name)
                TextField("Description", text: $draft.detail, axis: .vertical).lineLimit(2...4)
                TextField("Destination URL", text: $draft.destination)
                Text("Use HTTPS or an available NSite address such as https://inventory.ambulando.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Thumbnail URL", text: $draft.thumbnail)
                HStack {
                    LauncherLogoView(sources: preview,
                                     initials: PersonInitials.of(draft.name), workspace: workspace, size: 52)
                        .id(preview)
                    Button("Clear") {
                        draft.thumbnail = ""
                        draft.clearThumbnail = true
                    }.disabled(draft.thumbnail.isEmpty && preview.isEmpty)
                    Button("Upload to Blossom…") { choosing = true }
                }
            }
            .disabled(saving || upload != nil)
            if case .local = row {
                Text("Saved on this Mac. Changing the destination leaves installations and permissions intact. Blossom uploads are public even if you cancel.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Clear hides the thumbnail on Mac. The server may keep the original URL. Uploads to Blossom are public and can remain public even if you cancel.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if uploaded { Text("Image published. Save to use the URL in this listing.").font(.caption) }
            if let message = draft.validationError ?? failure {
                Text(message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if saving || upload != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { upload?.cancel(); dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                    .accessibilityIdentifier("listing.cancel")
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("listing.save")
                    .disabled(saving || upload != nil || draft.validationError != nil || draft == row.draft)
            }
        }
        .padding(24).frame(width: 520)
        .interactiveDismissDisabled(saving)
        .onDisappear { upload?.cancel() }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.png, .jpeg, .heic]) { result in
            do {
                file = try result.get()
                publishing = true
            } catch { failure = "No image selected." }
        }
        .alert("Publish this image publicly?", isPresented: $publishing, presenting: file) { url in
            Button("Cancel", role: .cancel) {}
            Button("Upload publicly") { publish(url) }
        } message: { url in
            Text("Primal Blossom will receive “\(url.lastPathComponent)” and your signed upload request. Anyone with the URL can view it. Canceling later or deleting the listing won’t remove the image.")
        }
    }

    private func publish(_ url: URL) {
        guard let context = model.listingContext(workspace, store) else { failure = "Workspace unavailable."; return }
        failure = nil
        upload = Task {
            defer { upload = nil }
            do {
                let image = try await Task.detached {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    return try PrimalAvatar(file: url)
                }.value
                try Task.checkCancellation()
                guard model.listingContext(workspace, store)?.connection.id == context.connection.id else { throw CancellationError() }
                let identity = context.sync.identity
                let signer = context.connection.signerNpub
                let address = try await image.upload { sha256Hex in
                    let event = try await identity.authorizeBlossomThumbnailUpload(
                        sha256Hex: sha256Hex, signer: signer)
                    return AmbulandoLocalAgent.NostrEvent(
                        id: event.id, pubkey: event.pubkey, created_at: Int64(event.created_at),
                        kind: event.kind, tags: event.tags, content: event.content, sig: event.sig)
                }
                try Task.checkCancellation()
                draft.thumbnail = address.absoluteString
                uploaded = true
            } catch {
                failure = "Upload not confirmed. Check your connection and use a JPEG, PNG or HEIC up to 10 MB and 40 megapixels."
            }
        }
    }

    private func save() {
        guard let context = model.listingContext(workspace, store) else { failure = "Workspace unavailable."; return }
        if case .local(let site) = row {
            do {
                try model.updateSiteRow(site, .edit(draft))
                dismiss()
            } catch {
                failure = "Check that the NSite address matches one available site, or reopen the listing."
            }
            return
        }
        guard case .web(let row) = row else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await context.sync.changeListing(.edit(draft), row: row, connection: context.connection, workspace: workspace)
                dismiss()
            } catch {
                failure = "Save not confirmed. Check access and connectivity. If the listing changed, reopen it before retrying."
                await context.sync.refreshToolbox(context.connection, workspace, force: true)
            }
        }
    }
}

enum ManagedListing: Identifiable {
    case web(PersonalWappRecord)
    case local(MacSiteListing)

    var id: String {
        switch self {
        case .web(let row): row.id
        case .local(let row): row.id
        }
    }
    var draft: AppListingDraft {
        switch self {
        case .web(let row): AppListingDraft(row)
        case .local(let row): row.draft
        }
    }
    var status: String {
        switch self {
        case .web(let row): row.status
        case .local(let row): row.status
        }
    }
}

extension AppModel {
    private var siteSources: [MacSiteListing] {
        guard let scope = siteScope else { return [] }
        let pins = publicSites.pins.filter { $0.scope == scope }.map {
            MacSiteListing(scope: scope, siteID: $0.id, name: $0.alias, host: $0.alias + ".ambulando")
        }
        return pins + (installedPrivateSites + linkedPrivateSites).compactMap { site in
            guard let host = site.manifest?.alias ?? site.link?.alias else { return nil }
            return MacSiteListing(scope: scope, siteID: site.id,
                                  name: site.manifest?.name ?? site.link?.title ?? host, host: host)
        }
    }

    private func catalog(_ scope: String) throws -> MacSiteCatalog {
        _ = publicSites.revision
        guard let data = UserDefaults.standard.data(forKey: "SiteListings." + scope) else { return MacSiteCatalog() }
        return try JSONDecoder().decode(MacSiteCatalog.self, from: data)
    }

    var siteRows: [MacSiteListing] {
        guard let scope = siteScope, let saved = try? catalog(scope) else { return [] }
        return saved.listings(scope: scope, sites: siteSources)
    }

    func updateSiteRow(_ row: MacSiteListing, _ change: AppListingChange) throws {
        guard let scope = siteScope, row.scope == scope else { throw NSiteFailure.stale }
        var saved = try catalog(scope)
        try saved.change(change, row: row, sites: siteSources)
        UserDefaults.standard.set(try JSONEncoder().encode(saved), forKey: "SiteListings." + scope)
        publicSites.revision += 1
    }

    func openListing(_ row: MacSiteListing) {
        guard row.status == "active", siteRows.contains(row),
              let url = WebContentPolicy.launchURL(row.draft.destination) else { return }
        guard let target = row.target else {
            if !NSiteAddress.reserved(url) { browser.launch(url) }
            return
        }
        guard let alias = NSiteAddress.alias(url) else { return }
        if let pin = publicSites.pins.first(where: { $0.id == target && $0.alias == alias && $0.scope == row.scope }) {
            openSite(pin)
        } else if let site = (installedPrivateSites + linkedPrivateSites).first(where: {
            $0.id == target && ($0.manifest?.alias ?? $0.link?.alias) == alias + ".ambulando"
        }) {
            requestPrivateSite(site)
        } else {
            notice = "This NSite is unavailable. Check its installation and access."
        }
    }

    struct SiteCard: Identifiable {
        let row: MacSiteListing
        let identifier: String
        let origin: String
        var id: String { row.id }
        var subtitle: String {
            row.draft.detail.isEmpty ? origin : row.draft.detail + " · " + origin
        }
    }

    var siteCards: [SiteCard] {
        let installed = installedPrivateSites
        let linked = linkedPrivateSites
        let pins = publicSites.pins
        return siteRows.map { row in
            var identifier = "apps.site." + row.id
            if let site = installed.first(where: { $0.id == row.id }) {
                identifier = "apps.private." + (site.manifest?.label ?? "")
            } else if let site = linked.first(where: { $0.id == row.id }) {
                identifier = "apps.private.download." + site.fileID
            }
            let origin: String
            if let pin = pins.first(where: { $0.id == row.target }) {
                origin = "Public · " + pin.alias + ".ambulando · " + pin.event.pubkey.prefix(12)
            } else if let site = linked.first(where: { $0.id == row.target }) {
                origin = "Download and review · " + (site.link?.alias ?? "")
            } else if let site = installed.first(where: { $0.id == row.target }) {
                origin = "Private · " + (site.manifest?.alias ?? "")
            } else {
                origin = row.target == nil ? row.draft.destination : "Unavailable · " + row.draft.destination
            }
            return SiteCard(row: row, identifier: identifier, origin: origin)
        }
    }
}
