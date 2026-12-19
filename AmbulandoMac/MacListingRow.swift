import AmbulandoCore
import AmbulandoLocalAgent
import SwiftUI
import UniformTypeIdentifiers

struct MacListingRow<Label: View>: View {
    @Environment(AppModel.self) private var model
    let row: PersonalWappRecord
    let workspace: WorkspaceRecord
    let store: LocalStore
    @ViewBuilder let label: () -> Label
    @State private var editing: PersonalWappRecord?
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
        .alert("Delete “\(row.title)”?", isPresented: $deleting) {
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
        let original = row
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

private struct ListingEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let row: PersonalWappRecord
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

    init(row: PersonalWappRecord, workspace: WorkspaceRecord, store: LocalStore) {
        self.row = row
        self.workspace = workspace
        self.store = store
        _draft = State(initialValue: AppListingDraft(row))
    }

    private var preview: [LauncherLogoSource] {
        if draft.thumbnail == AppListingDraft(row).thumbnail && !draft.clearThumbnail { return row.logoCandidates }
        return LauncherLogoSource(draft.thumbnail).map { [$0] } ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit web app").font(.title2.bold())
            Form {
                TextField("Name", text: $draft.name)
                TextField("Description", text: $draft.detail, axis: .vertical).lineLimit(2...4)
                TextField("Destination URL", text: $draft.destination)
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
            Text("Clear hides the thumbnail on Mac. The server may keep the original URL. Uploads to Blossom are public and can remain public even if you cancel.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
                    .disabled(saving || upload != nil || draft.validationError != nil || draft == AppListingDraft(row))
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
