import AmbulandoCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
import PDFKit

/// The Mac screen for a generic file (images, PDFs, text, anything else): its badge, name and kind; Download, Quick Look,
/// Save As and Open in the default app; the file drawn inline where that is safe; and the properties in a rail at 900pt
/// and wider (a grid under the name when narrower). It is reached only through `FileDetailView`'s routing, after goal and
/// whiteboard/HTML artefacts have taken their own native screens.
///
/// The inline preview has fixed limits: files over 25 MB are never decoded here (Download, Save As and Open remain),
/// text shows at most the first 256 KB and 2,000 lines verbatim (never interpreted as markup), images are downsampled,
/// and nothing is drawn while the app is locked. The fetch uses the same checked, deadline-bound route as Download and
/// is cancelled when the screen goes away.
struct MacFileDetail: View {
    @Environment(AppModel.self) private var model
    let fileId: String
    let workspace: WorkspaceRecord
    let store: LocalStore

    @State private var snapshot = LiveQuery<MacFileSnapshot>(initial: MacFileSnapshot())
    /// The checked copy on this Mac, once fetched here (the stored snapshot only knows what was cached when it loaded).
    @State private var local: URL?
    @State private var loading = false
    @State private var previewError: String?
    @State private var quickLook: URL?
    @State private var downloadTask: Task<Void, Never>?
    @State private var fetchTask: Task<Void, Never>?
    @State private var downloading = false
    @State private var downloadError: String?
    @State private var savedDownload: URL?
    /// The account/workspace boundary this screen opened under; a decode that finishes under another one never counts as a read.
    @State private var openedBoundary: WorkspaceBoundary?

    @State private var blossom = FileBlossom.Panel()
    @State private var confirming = false
    @State private var blossomJob: Task<Void, Never>?

    private static let railWidth: CGFloat = 900

    private var cached: URL? { local ?? snapshot.value.cached }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= Self.railWidth
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    main(wide: wide)
                        .padding(.horizontal, 32).padding(.vertical, 20)
                        .frame(maxWidth: 900, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if wide, let file = snapshot.value.file {
                    Rectangle().fill(Amb.border).frame(width: 0.5)
                    ScrollView { rail(file).padding(20) }.frame(width: 280 * min(TextScale.shared.factor, 1.3))
                }
            }
        }
        .background(Amb.background)
        .fixtureLabel()
        .navigationTitle(snapshot.value.file?.displayName ?? "File")
        .quickLookPreview($quickLook)
        .task { openedBoundary = model.selectedWorkspaceBoundary; start() }
        .onChange(of: snapshot.value.file) { old, new in
            guard old?.id != new?.id || old?.rowVersion != new?.rowVersion ||
                    old?.storageObjectId != new?.storageObjectId || old?.sha256 != new?.sha256 else { return }
            fetchTask?.cancel()
            loading = false
            local = nil
            previewError = nil
            autoPreview()
        }
        .onChange(of: model.isUnlocked) { _, unlocked in if unlocked { autoPreview() } else { fetchTask?.cancel(); loading = false; local = nil } }
        .task(id: blossomTarget) {
            blossomJob?.cancel()
            confirming = false
            blossom = FileBlossom.Panel()
            if let target = blossomTarget { loadBlossom(target) }
        }
        .onDisappear {
            downloadTask?.cancel()
            fetchTask?.cancel()
            blossomJob?.cancel()
            confirming = false
            blossom = FileBlossom.Panel()
        }
    }

    private var place: String? {
        guard let file = snapshot.value.file, let channel = snapshot.value.choice.channelName(file.channelId) else { return nil }
        return "#\(channel)"
    }

    // MARK: Main column

    @ViewBuilder private func main(wide: Bool) -> some View {
        if let file = snapshot.value.file {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    FileBadge(text: FileKind.badge(file)).scaleEffect(1.3).frame(width: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.displayName).font(Amb.editorial).foregroundStyle(Amb.foreground).textSelection(.enabled)
                            .accessibilityIdentifier("file.name")
                        Text([FileKind.word(file), byteLabel(file.sizeBytes)].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                    }
                }
                if let description = file.description, !description.isEmpty {
                    Text(description).font(.amb(.subheadline)).foregroundStyle(Amb.secondaryForeground).textSelection(.enabled)
                }
                if !wide { grid(file); blossomProperty }
                actions(file)
                if model.isUnlocked, model.transferQueue != nil, TransferPlayer.supports(file) { TransferPlayer(file: file) }
                else { preview(file) }
            }
        } else if snapshot.loaded {
            SyncNote(text: "This file is not on this \(Device.name).")
        }
    }

    private var blossomTarget: FileBlossom? {
        guard model.isUnlocked, let boundary = openedBoundary, boundary == model.selectedWorkspaceBoundary,
              workspace.id == boundary.workspaceId, workspace.appNpub == boundary.appNpub,
              snapshot.value.file?.id == fileId else { return nil }
        return snapshot.value.blossom
    }

    private func loadBlossom(_ target: FileBlossom, publish: Bool = false) {
        guard target == blossomTarget, let connection = model.connection, let sync = model.sync,
              let token = blossom.begin(target, publish: publish) else { return }
        blossomJob?.cancel()
        blossomJob = Task {
            let result = try? await sync.blossom(connection, workspace, target: target, publish: publish)
            guard !Task.isCancelled, target == blossomTarget else { return }
            blossom.finish(token, result)
        }
    }

    @ViewBuilder private func blossomAction(_ file: FileRecord) -> some View {
        if let target = blossomTarget, target == blossom.target {
            switch blossom.status {
            case .ready(let number):
                Button("Publish to Blossom") { blossom.ask(); confirming = true }
                    .accessibilityIdentifier("file.publishBlossom")
                    .alert("Publish publicly to Blossom?", isPresented: $confirming) {
                        Button("Cancel", role: .cancel) { blossom.cancel() }
                        Button("Publish publicly", role: .destructive) { loadBlossom(target, publish: true) }
                    } message: {
                        Text("Anyone can download “\(file.displayName)” (version \(number)) without signing in. Copies may remain public. Workspace permissions stay unchanged.")
                    }
            case .shared(let link, _):
                Button("Copy Blossom link") { Pasteboard.copy(link) }
                    .accessibilityIdentifier("file.copyBlossom")
            case .denied:
                Text("No permission to publish").font(.amb(.footnote))
            case nil:
                if blossom.pending != nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Checking Blossom")
                } else {
                    Button("Retry Blossom status") { loadBlossom(target) }
                }
            }
        }
    }

    @ViewBuilder private var blossomProperty: some View {
        if let target = blossomTarget, target == blossom.target, case .shared(let link, let byYou) = blossom.status {
            VStack(alignment: .leading, spacing: 4) {
                Text(byYou ? "Blossom · Published by you" : "Blossom · Identical bytes are public")
                    .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                Text(link).font(.amb(.caption, design: .monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Copy Blossom link") { Pasteboard.copy(link) }.buttonStyle(.ambCompactSecondary)
            }
        }
    }

    // MARK: Actions

    @ViewBuilder private func actions(_ file: FileRecord) -> some View {
        ComposerFlow(spacing: 8) {
            if downloading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Downloading…").font(.amb(.footnote)).foregroundStyle(Amb.secondaryForeground)
                    Button("Cancel download") { model.transferQueue?.cancelDownload(file); downloadTask?.cancel() }.buttonStyle(.ambCompactSecondary)
                        .accessibilityIdentifier("file.cancelDownload")
                }
            } else {
                Button { beginDownload(file) } label: { Label(downloadError == nil ? "Download" : "Retry download", systemImage: "arrow.down") }
                    .buttonStyle(.ambCompactPrimary)
                    .disabled(!model.isUnlocked)
                    .accessibilityIdentifier("file.download")
                if model.isUnlocked, let boundary = openedBoundary, boundary == model.selectedWorkspaceBoundary,
                   boundary.workspaceId == file.workspaceId {
                    // `.nsite` offers installation; a legacy `.zip` keeps ordinary actions with a secondary review.
                    NSiteFileActions(file: file).buttonStyle(.ambCompactSecondary)
                }
                if let cached, model.isUnlocked {
                    Button { quickLook = cached } label: { Label("Quick Look", systemImage: "eye") }
                        .buttonStyle(.ambCompactSecondary)
                        .accessibilityIdentifier("file.preview")
                    Button { MacFiles.saveCopy(of: cached, suggestedName: file.displayName) } label: { Label("Save As…", systemImage: "square.and.arrow.down") }
                        .buttonStyle(.ambCompactSecondary)
                        .accessibilityIdentifier("file.saveAs")
                    Button { NSWorkspace.shared.open(cached) } label: { Label("Open in Default App", systemImage: "arrow.up.forward.app") }
                        .buttonStyle(.ambCompactSecondary)
                        .accessibilityIdentifier("file.openExternally")
                    ShareLink(item: cached) { Label("Share…", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.ambCompactSecondary)
                }
                Button { Pasteboard.copy(FileKind.reference(file)) } label: { Label("Copy reference", systemImage: "link") }
                    .buttonStyle(.ambCompactSecondary)
                    .accessibilityIdentifier("file.copyReference")
                blossomAction(file).buttonStyle(.ambCompactSecondary)
            }
        }
        if let savedDownload {
            HStack(spacing: 6) {
                Image(systemName: "checkmark").foregroundStyle(Amb.success)
                Text("Saved \(savedDownload.lastPathComponent) to Downloads").accessibilityIdentifier("file.saved")
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([savedDownload]) }
                    .buttonStyle(.plain).foregroundStyle(Amb.foreground).underline()
            }
            .font(.amb(.footnote)).foregroundStyle(Amb.secondaryForeground)
        }
        if let downloadError {
            Text(downloadError).font(.amb(.footnote)).foregroundStyle(Amb.destructive).accessibilityIdentifier("file.downloadError")
        }
        if !model.isUnlocked {
            Text("Unlock to download or preview this file.").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
        }
        Text("Download saves a checked copy in Downloads. Existing files are kept.").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
    }

    // MARK: Preview

    @ViewBuilder private func preview(_ file: FileRecord) -> some View {
        let stage = RoundedRectangle(cornerRadius: Amb.radiusPanel, style: .continuous)
        Group {
            if !MacFilePreview.previewable(file) {
                note(badge: FileKind.badge(file), "No inline preview for \(FileKind.word(file).lowercased()) files. Download it, then open it from Finder or your default app.")
            } else if !model.isUnlocked {
                note(badge: FileKind.badge(file), "Unlock to preview this file.")
            } else if let cached {
                // A file read is recorded only when the CURRENT record's verified copy has actually decoded; a failed or withheld preview, or a
                // copy that is not this record, never counts. (Mac has no historical-version viewer, so none can reach here.)
                MacFilePreview(url: cached, file: file, onDecoded: { markReadIfStillCurrent(file) })
                    .accessibilityIdentifier("file.previewView")
            } else if loading {
                VStack(spacing: 10) { ProgressView().controlSize(.small); Text("Loading preview…") }
                    .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
            } else if let previewError {
                VStack(spacing: 10) {
                    Text(previewError).font(.amb(.footnote)).foregroundStyle(Amb.destructive).multilineTextAlignment(.center)
                    Button("Try again") { fetch(file) }.buttonStyle(.ambCompactSecondary)
                }
            } else {
                VStack(spacing: 10) {
                    Button("Show preview") { fetch(file) }.buttonStyle(.ambCompactSecondary).accessibilityIdentifier("file.showPreview")
                    Text("Downloads \(byteLabel(file.sizeBytes)) to this Mac first.").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 320, maxHeight: 520)
        .background(Amb.canvas, in: stage)
        .clipShape(stage)
        .overlay(stage.stroke(Amb.border, lineWidth: 1))
    }

    private func note(badge: String, _ text: String) -> some View {
        VStack(spacing: 10) {
            Text(badge).font(.amb(.footnote).weight(.semibold)).foregroundStyle(Amb.secondaryForeground)
                .frame(width: 60, height: 60).background(Amb.muted, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityHidden(true)
            Text(text).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground).multilineTextAlignment(.center).frame(maxWidth: 320)
        }
        .padding()
    }

    /// A decoded preview counts as the person's read only while this screen is still the current one for the same account, workspace, unlock and record revision.
    private func markReadIfStillCurrent(_ file: FileRecord) {
        guard model.previewMayMarkRead(file, current: snapshot.value.file, workspace: workspace, boundary: openedBoundary) else { return }
        model.markViewed(.file, file.id, in: workspace)
    }

    /// Previewable files up to the cap are fetched when the screen opens.
    private func autoPreview() {
        guard let file = snapshot.value.file, cached == nil, model.isUnlocked, MacFilePreview.previewable(file) else { return }
        fetch(file)
    }

    /// The checked copy, from the cache or Tower (the same route and 120 s deadline as Download).
    private func fetch(_ file: FileRecord) {
        guard !loading else { return }
        loading = true
        previewError = nil
        fetchTask = Task { @MainActor in
            defer { if !Task.isCancelled { loading = false } }
            let operation = Task { try await model.fileForExport(file, in: workspace) }
            let deadline = Task { try? await Task.sleep(for: .seconds(120)); if !Task.isCancelled { operation.cancel() } }
            defer { deadline.cancel() }
            do {
                let url = try await withTaskCancellationHandler { try await operation.value } onCancel: { operation.cancel() }
                try Task.checkCancellation()
                local = url
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                previewError = "Couldn't load the preview: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Properties

    private func rail(_ file: FileRecord) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Properties").font(.amb(.footnote).weight(.semibold)).foregroundStyle(Amb.mutedForeground)
            blossomProperty
            ForEach(Array(properties(file).enumerated()), id: \.offset) { _, property in
                if property.0.isEmpty {
                    Rectangle().fill(Amb.border).frame(height: 0.5)
                } else {
                    HStack(alignment: .center, spacing: 10) {
                        Text(property.0).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                            .frame(width: 82 * min(TextScale.shared.factor, 1.3), alignment: .leading)
                        property.1
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    private func grid(_ file: FileRecord) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            ForEach(Array(properties(file).filter { !$0.0.isEmpty }.prefix(4).enumerated()), id: \.offset) { _, property in
                GridRow {
                    Text(property.0).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                    property.1
                }
            }
        }
    }

    /// Kind, Size, Channel, Folder; who uploaded it (only when Tower says), when; the checksum. "" is a divider.
    private func properties(_ file: FileRecord) -> [(String, AnyView)] {
        func plain(_ text: String, mono: Bool = false) -> AnyView {
            AnyView(Text(text).font(mono ? .amb(.caption, design: .monospaced) : .amb(.footnote)).foregroundStyle(Amb.secondaryForeground)
                .lineLimit(1).textSelection(.enabled))
        }
        var out: [(String, AnyView)] = [("Kind", plain(FileKind.word(file)))]
        if let size = file.sizeBytes { out.append(("Size", plain(byteLabel(size)))) }
        if let place { out.append(("Channel", plain(place))) }
        out.append(("Folder", plain(snapshot.value.folder ?? "None")))
        out.append(("", AnyView(EmptyView())))
        if let uploader = snapshot.value.uploader {
            out.append(("Uploaded by", AnyView(HStack(spacing: 6) {
                PersonAvatar(person: snapshot.value.people.person(uploader), size: 18)
                Text(snapshot.value.people.person(uploader).name)
            }.font(.amb(.footnote)).foregroundStyle(Amb.secondaryForeground))))
        }
        out.append(("Uploaded", plain(ChatTime.label(file.createdAt))))
        out.append(("Updated", plain(ChatTime.label(file.updatedAt))))
        if let sha = file.sha256, sha.count > 12 {
            out.append(("", AnyView(EmptyView())))
            out.append(("Checksum", plain("\(sha.prefix(4)) \(sha.dropFirst(4).prefix(4)) … \(sha.suffix(4))", mono: true)))
        }
        return out
    }

    // MARK: Download (a checked copy into Downloads, 120 s deadline, cancellable)

    private func beginDownload(_ file: FileRecord) {
        guard !downloading else { return }
        downloading = true
        downloadError = nil
        savedDownload = nil
        downloadTask = Task { @MainActor in
            defer { downloading = false; downloadTask = nil }
            do {
                savedDownload = try await MacFileTransfer.saveToDownloads(file, in: workspace, model: model)
            } catch is CancellationError {
                downloadError = "Download cancelled or timed out. Try Download again."
            } catch {
                downloadError = "Could not save download: \(error.localizedDescription). Try Download again."
            }
        }
    }

    private func start() {
        let workspace = workspace, w = workspace.id, id = fileId, store = store, cache = model.fileCache
        snapshot.start(store: store, matches: { ($0.workspaceId == w && [.files, .channels, .folders, .members].contains($0.table)) || $0.table == .profiles }) {
            let file = try await store.reader.file(workspaceId: w, id: id)
            var value = MacFileSnapshot(file: file, cached: file.flatMap { cache?.cached($0) }, choice: try await scopeChoice(store, w))
            if let file, let folder = file.folderId {
                value.folder = try await store.reader.folders(workspaceId: w, channelId: file.channelId).first { $0.id == folder }?.title
            }
            value.blossom = workspace.hasPrivateSync ? nil : file.flatMap(FileBlossom.init)
            value.uploader = file.flatMap(MacFileSnapshot.uploader)
            value.people = try await store.reader.people(workspaceId: w)
            return value
        }
    }
}

struct MacFileSnapshot: Sendable, Equatable {
    var file: FileRecord?
    var cached: URL?
    var blossom: FileBlossom?
    var choice = ScopeChoice()
    var folder: String?
    var uploader: String?
    var people = PeopleDirectory()

    /// Who uploaded the file, only when Tower's record names them (the app has no other source).
    static func uploader(_ file: FileRecord) -> String? {
        guard let o = try? JSONSerialization.jsonObject(with: file.raw) as? [String: Any] else { return nil }
        for key in ["created_by_actor_npub", "created_by_npub", "uploaded_by_npub"] {
            if let npub = o[key] as? String, !npub.isEmpty { return npub }
        }
        return nil
    }
}

/// The file drawn inline, within fixed limits: an image (downsampled), a PDF's pages, or the verbatim text of a text, CSV
/// or code file with line numbers. Anything else, anything over 25 MB, and binary data under a text name is not drawn.
struct MacFilePreview: View {
    nonisolated static let maxBytes = 25 * 1024 * 1024
    nonisolated static let maxTextBytes = 256 * 1024
    nonisolated static let maxLines = 2000
    nonisolated static let maxImagePixels = 2400

    enum Kind { case image, pdf, text }

    let url: URL
    let file: FileRecord
    /// Called once an image, PDF or text has decoded and was handed to the view (not proof that it has been drawn), never for an unavailable or failed one, and never after cancellation.
    var onDecoded: (() -> Void)? = nil
    @State private var content: Content?

    enum Content {
        case image(NSImage, pixels: String)
        case pdf(PDFDocument)
        case text(lines: [String], truncated: Bool)
        case unavailable(String)
    }

    static func kind(_ file: FileRecord) -> Kind? {
        guard let type = FileKind.type(file) else { return nil }
        if type.conforms(to: .pdf) { return .pdf }
        if type.conforms(to: .svg) { return nil }
        if type.conforms(to: .image) { return .image }
        if [.text, .sourceCode, .json, .commaSeparatedText, .xml, .yaml].contains(where: type.conforms) { return .text }
        return nil
    }

    /// Whether the file is of a kind drawn here and within the size cap.
    static func previewable(_ file: FileRecord) -> Bool {
        kind(file) != nil && (file.sizeBytes ?? 0) <= maxBytes
    }

    var body: some View {
        Group {
            switch content {
            case .image(let image, let pixels):
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .padding(14).background(Amb.card).clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Amb.border))
                    .padding(24)
                    .overlay(alignment: .bottomLeading) { Text(pixels).font(.amb(.caption2)).foregroundStyle(Amb.mutedForeground).padding(10) }
                    .accessibilityLabel("Image preview, \(pixels)")
            case .pdf(let document):
                PDFPreview(document: document)
            case .text(let lines, let truncated):
                VStack(spacing: 0) {
                    GeometryReader { proxy in
                        ScrollView([.vertical, .horizontal]) {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                                        Text(verbatim: "\(index + 1)").foregroundStyle(Amb.mutedForeground).frame(width: 36, alignment: .trailing)
                                        Text(verbatim: line.isEmpty ? " " : line).foregroundStyle(Amb.foreground).textSelection(.enabled)
                                    }
                                }
                            }
                            .font(.amb(.caption, design: .monospaced))
                            .padding(.horizontal, 16).padding(.vertical, 14)
                            .frame(minWidth: proxy.size.width, minHeight: proxy.size.height, alignment: .topLeading)
                        }
                    }
                    if truncated {
                        Text("Showing the start of the file. Download it to see everything.")
                            .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).padding(8)
                    }
                }
                .background(Amb.card)
            case .unavailable(let reason):
                Text(reason).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground).multilineTextAlignment(.center).padding()
            case nil:
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            let loaded = await Self.load(url: url, file: file)
            // A task cancelled while loading (navigation, another file, a new URL) neither shows nor reports anything.
            guard !Task.isCancelled else { return }
            content = loaded
            if case .unavailable = loaded { return }
            onDecoded?()    // the content decoded and was handed to the view; that it has been drawn is not claimed
        }
    }

    static func load(url: URL, file: FileRecord) async -> Content {
        guard let kind = kind(file) else { return .unavailable("No inline preview for this kind of file.") }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= maxBytes else { return .unavailable("This file is larger than 25 MB, so it is not previewed here. Download it instead.") }
        switch kind {
        case .image:
            let result = await Task.detached { () -> (CGImage, Int, Int)? in
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
                let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0, height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
                let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                kCGImageSourceThumbnailMaxPixelSize: maxImagePixels]
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { ($0, width, height) }
            }.value
            guard let (image, width, height) = result else { return .unavailable("This image could not be drawn. Download it, then open it from Finder.") }
            return .image(NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)), pixels: "\(width) × \(height) px")
        case .pdf:
            guard let document = PDFDocument(url: url), document.pageCount > 0 else { return .unavailable("This PDF could not be drawn. Download it, then open it from Finder.") }
            return .pdf(document)
        case .text:
            let lines = await Task.detached { () -> ([String], Bool)? in
                guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                defer { try? handle.close() }
                guard let data = try? handle.read(upToCount: maxTextBytes + 1) else { return nil }
                // Binary data under a text name is not shown as text.
                guard !data.prefix(8192).contains(0) else { return nil }
                var truncated = data.count > maxTextBytes
                var all = String(decoding: data.prefix(maxTextBytes), as: UTF8.self).components(separatedBy: .newlines)
                if all.count > maxLines { all = Array(all.prefix(maxLines)); truncated = true }
                return (all, truncated)
            }.value
            guard let (all, truncated) = lines else { return .unavailable("This file does not look like text, so it is not previewed. Download it instead.") }
            return .text(lines: all, truncated: truncated)
        }
    }
}

private struct PDFPreview: NSViewRepresentable {
    let document: PDFDocument
    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.backgroundColor = .clear
        view.document = document
        return view
    }
    func updateNSView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
    }
}
#endif

extension AppModel {
    /// Whether a file preview that has just decoded may count as the person's read: the app is unlocked, the same account/workspace is still selected, this file is still the
    /// screen on top of the Files path, and the stored record is still the revision (row version, checksum, not archived) that was decoded. Anything else (navigated away,
    /// switched workspace, locked, replaced or revoked) leaves the file unread.
    func previewMayMarkRead(_ file: FileRecord, current: FileRecord?, workspace: WorkspaceRecord, boundary: WorkspaceBoundary?) -> Bool {
        guard isUnlocked, let boundary, selectedWorkspaceBoundary == boundary, selectedWorkspace?.id == workspace.id, selectedWorkspace?.appNpub == workspace.appNpub,
              let key = Self.pathKey(mode), self[keyPath: key].last == .file(workspaceId: workspace.id, fileId: file.id),
              let current, current.id == file.id, current.rowVersion == file.rowVersion, current.sha256 == file.sha256, !current.archived else { return false }
        return true
    }
}
