import AmbulandoCore
import PhotosUI
import QuickLook
import SwiftUI
#if os(macOS)
import AppKit
#endif
import UniformTypeIdentifiers

struct FileGroup: Sendable, Equatable, Identifiable {
    let channel: ChannelRecord
    let folders: [(folder: FolderRecord, files: [FileRecord])]
    let loose: [FileRecord]
    var id: String { channel.id }

    static func == (a: FileGroup, b: FileGroup) -> Bool {
        a.channel == b.channel && a.loose == b.loose && a.folders.count == b.folders.count
            && zip(a.folders, b.folders).allSatisfy { $0.folder == $1.folder && $0.files == $1.files }
    }
}

struct FilesSnapshot: Sendable, Equatable {
    var groups: [FileGroup] = []
    var uploads: [WriteItem] = []
    var choice = ScopeChoice()
}

struct FilesView: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore
    /// The shared sidebar context (scope, channel or Home); the list reads and new records are written inside it.
    private var context: WorkContext { model.context }
    private var scopeId: String? { model.context.scopeId }
    @State private var snapshot = LiveQuery<FilesSnapshot>(initial: FilesSnapshot())
    @State private var dropped: [NSItemProvider] = []
    @State private var uploading = false
    @State private var search = ""
    @AppStorage("files.list.sort.v1") private var sortJSON = "{}"
    @AppStorage("files.list.group.v1") private var groupJSON = "{}"

    private var preferenceKey: String { "\(model.connection?.id ?? "")/\(workspace.appNpub)/\(workspace.id)/\(model.identity.npub ?? "")" }
    private func preference(_ json: String) -> String? {
        ((try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any])?[preferenceKey] as? String
    }
    private func save(_ value: String, in json: inout String) {
        var all = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        all[preferenceKey] = value
        if let data = try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys]) { json = String(decoding: data, as: UTF8.self) }
    }

    var body: some View {
        #if os(macOS)
        macTable
        #else
        phoneList
        #endif
    }

    #if os(macOS)
    private var sortBinding: Binding<MacFileSort> {
        Binding(get: { preference(sortJSON).flatMap(MacFileSort.init(rawValue:)) ?? .updated }, set: { save($0.rawValue, in: &sortJSON) })
    }
    private var groupBinding: Binding<MacFileGrouping> {
        Binding(get: { preference(groupJSON).flatMap(MacFileGrouping.init(rawValue:)) ?? .channel }, set: { save($0.rawValue, in: &groupJSON) })
    }

    private var macTable: some View {
        VStack(spacing: 0) {
            ListHeaderBar {
                MacChannelToolbar(prompt: "Search files", search: $search, identifier: "files.search") {
                    AmbTableToolbarMenu(symbol: "arrow.up.arrow.down", title: "Sort", values: MacFileSort.allCases, label: \.label, selection: sortBinding, identifier: "files.sort")
                    AmbTableToolbarMenu(symbol: "rectangle.grid.1x2", title: "Group", values: MacFileGrouping.allCases, label: \.label, selection: groupBinding, identifier: "files.group")
                } action: {
                    Button { uploading = true } label: { ChannelActionLabel(title: "Upload file", symbol: "arrow.up") }
                        .buttonStyle(.plain).accessibilityLabel("Upload file").accessibilityIdentifier("files.upload")
                }
            }
            MacFileList(workspace: workspace, snapshot: snapshot.value, search: search, sort: sortBinding.wrappedValue,
                        grouping: groupBinding.wrappedValue, sortBinding: sortBinding)
                .overlay {
                    if snapshot.loaded && snapshot.value.groups.isEmpty && snapshot.value.uploads.isEmpty {
                        EmptyNote(title: "No files", systemImage: "folder", detail: model.isUnlocked ? "Files in this scope appear here. Click Upload file." : "Unlock to load files.")
                    }
                }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            dropped = providers
            uploading = true
            return true
        }
        .navigationTitle("Files")
        .sheet(isPresented: $uploading, onDismiss: { dropped = [] }) { UploadSheet(workspace: workspace, choice: snapshot.value.choice, context: context, dropped: dropped) }
        .refreshable { model.openFiles(workspace, scopeId: scopeId, force: true) }
        .task(id: model.context) { start(); model.openFiles(workspace, scopeId: scopeId) }
        .onChange(of: model.identity) { _, state in if case .unlocked = state { model.openFiles(workspace, scopeId: scopeId) } }
    }
    #endif

    private var phoneList: some View {
        List {
            if !snapshot.value.uploads.isEmpty {
                Section("Uploading") {
                    ForEach(snapshot.value.uploads) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Label(item.string("display_name") ?? "File", systemImage: "arrow.up.doc").font(.amb(.subheadline).weight(.semibold))
                            WriteStatusLine(item: item, label: "Upload")
                        }
                        .accessibilityIdentifier("upload.row")
                    }
                }
            }
            ForEach(snapshot.value.groups) { group in
                Section("#\(snapshot.value.choice.channelName(group.channel.id) ?? "Channel")") {
                    ForEach(group.folders, id: \.folder.id) { entry in
                        DisclosureGroup {
                            ForEach(entry.files) { fileRow($0) }
                            if entry.files.isEmpty { Text("Empty folder").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground) }
                        } label: {
                            Label(entry.folder.title, systemImage: "folder").foregroundStyle(Amb.foreground).appRowTextSize()
                        }
                        .accessibilityIdentifier("folder.\(entry.folder.title)")
                    }
                    ForEach(group.loose) { fileRow($0) }
                }
            }
        }
        .groupedList()
        .scrollContentBackground(.hidden)
        .overlay {
            if snapshot.loaded && snapshot.value.groups.isEmpty && snapshot.value.uploads.isEmpty {
                EmptyNote(title: "No files", systemImage: "folder", detail: model.isUnlocked ? "Files in this scope appear here. Tap + to upload." : "Unlock to load files.")
            }
        }
        .navigationTitle("Files")
        .safeAreaInset(edge: .top, spacing: 0) {
            ListHeaderBar {
                Spacer()
                Button { uploading = true } label: { Image(systemName: "plus.circle.fill").font(.amb(.title2)) }
                    .accessibilityLabel("Upload").accessibilityIdentifier("files.upload")
            }
        }
        .sheet(isPresented: $uploading) { UploadSheet(workspace: workspace, choice: snapshot.value.choice, context: context) }
        .refreshable { model.openFiles(workspace, scopeId: scopeId, force: true) }
        .task(id: model.context) { start(); model.openFiles(workspace, scopeId: scopeId) }
        .onChange(of: model.identity) { _, state in if case .unlocked = state { model.openFiles(workspace, scopeId: scopeId) } }
    }

    private func fileRow(_ file: FileRecord) -> some View {
        NavigationLink(value: WorkRoute.file(workspaceId: workspace.id, fileId: file.id)) {
            HStack(spacing: 10) {
                Image(systemName: FileIcon.name(file.contentType)).foregroundStyle(Amb.primaryText).frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.displayName).font(.amb(.subheadline)).foregroundStyle(Amb.foreground).lineLimit(2)
                    Text([byteLabel(file.sizeBytes), ChatTime.label(file.updatedAt)].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                }
            }
        }
        .accessibilityIdentifier("file.\(file.displayName)")
    }

    private func start() {
        let w = workspace.id, context = context, store = store, connection = model.connection?.id ?? ""
        snapshot.start(store: store, matches: { ($0.workspaceId == w && [.files, .folders, .writes, .channels, .scopes, .members].contains($0.table)) || $0.table == .profiles }) {
            let choice = try await scopeChoice(store, w)
            let files = try await store.reader.files(workspaceId: w, context: context)
            let byChannel = Dictionary(grouping: files, by: \.channelId)
            var groups: [FileGroup] = []
            for channel in choice.channels(in: context) {
                let folders = try await store.reader.folders(workspaceId: w, channelId: channel.id)
                let all = byChannel[channel.id] ?? []
                let folderIds = Set(folders.map(\.id))
                guard !all.isEmpty || !folders.isEmpty else { continue }
                groups.append(FileGroup(channel: channel, folders: folders.map { f in (f, all.filter { $0.folderId == f.id }) },
                                        loose: all.filter { $0.folderId == nil || !folderIds.contains($0.folderId!) }))
            }
            let uploads = try await store.reader.writes(connectionId: connection, workspaceId: w).filter { $0.kind == .fileUpload }
            return FilesSnapshot(groups: groups, uploads: uploads, choice: choice)
        }
    }
}

enum FileIcon {
    static func name(_ type: String?) -> String {
        let t = (type ?? "").lowercased()
        if t.hasPrefix("image/") { return "photo" }
        if t.hasPrefix("video/") { return "film" }
        if t.hasPrefix("audio/") { return "waveform" }
        if t.contains("pdf") { return "doc.richtext" }
        if t.contains("csv") || t.contains("spreadsheet") { return "tablecells" }
        if t.hasPrefix("text/") { return "doc.plaintext" }
        return "doc"
    }
}

// MARK: Detail and preview

struct FileDetailSnapshot: Sendable, Equatable {
    var file: FileRecord?
    var cached: URL?
    var choice = ScopeChoice()
}

struct FileDetailView: View {
    @Environment(AppModel.self) private var model
    let fileId: String
    let workspace: WorkspaceRecord
    let store: LocalStore
    var renderArtefact = true
    @State private var snapshot = LiveQuery<FileDetailSnapshot>(initial: FileDetailSnapshot())
    @State private var preview: URL?
    @State private var downloadTask: Task<Void, Never>?
    @State private var downloading = false
    @State private var downloadError: String?
    @State private var savedDownload: URL?
    @State private var exportFile: BrowserDownloadFile?
    @State private var exporting = false
    @State private var diskExport: URL?
    @State private var choosingDestination = false

    var body: some View {
        Group {
            if renderArtefact, model.goalsModel(for: workspace, allAccessible: true)?.goal(fileId) != nil {
                GoalDetailView(fileId: fileId, workspace: workspace, store: store)
            } else if renderArtefact, let file = snapshot.value.file, GoalFiles.isGoal(file) {
                // A goal File (for example one an agent created, opened from a mention) opens as the goal, not its JSON.
                // Reads and edits still go through Tower as this identity.
                GoalDetailView(fileId: file.id, workspace: workspace, store: store)
            } else if renderArtefact, let file = snapshot.value.file, let type = ArtefactType.file(file) {
                FileArtefactView(file: file, type: type, workspace: workspace)
            } else {
                #if os(macOS)
                if renderArtefact { MacFileDetail(fileId: fileId, workspace: workspace, store: store) } else { detail }
                #else
                detail
                #endif
            }
        }
        .task {
            start()
            if renderArtefact, let goals = model.goalsModel(for: workspace, allAccessible: true), goals.goal(fileId) == nil {
                let retainedFile = try? await store.reader.file(workspaceId: workspace.id, id: fileId)
                // An already-loaded list may predate a newly mentioned SQL goal, which has no File row.
                if retainedFile.map(GoalFiles.isGoal) ?? true { await goals.refresh() }
            }
            // A SQL-created goal has no File row. A generic File 404 must not tombstone its valid cached Goal UUID.
            if renderArtefact, model.goalsModel(for: workspace, allAccessible: true)?.goal(fileId)?.storage == .relational { return }
            if let sync = model.sync, let c = model.connection { await sync.refreshArtefactFile(c, workspace, fileId: fileId) }
        }
    }

    private var detail: some View {
        List {
            if let file = snapshot.value.file {
                Section {
                    HStack(spacing: 14) {
                        Image(systemName: FileIcon.name(file.contentType)).font(.amb(.largeTitle)).foregroundStyle(Amb.primaryText)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(file.displayName).font(.amb(.headline)).accessibilityIdentifier("file.name")
                            Text([file.contentType, byteLabel(file.sizeBytes)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                        }
                    }
                    if model.isUnlocked, model.transferQueue != nil, TransferPlayer.supports(file) { TransferPlayer(file: file) }
                    if let channel = snapshot.value.choice.channelName(file.channelId) { LabeledContent("Channel", value: "#\(channel)").appRowTextSize() }
                    LabeledContent("Updated", value: ChatTime.label(file.updatedAt)).appRowTextSize()
                    if let description = file.description, !description.isEmpty { Text(description).font(.amb(.footnote)) }
                }
                Section {
                    if downloading {
                        HStack { ProgressView(); Text("Downloading…") }.appRowTextSize()
                        Button("Cancel download") { model.transferQueue?.cancelDownload(file); downloadTask?.cancel() }
                    } else {
                        Button { beginDownload(file) } label: { Label(downloadError == nil ? "Download" : "Retry download", systemImage: "arrow.down.circle").appRowTextSize() }
                            .disabled(!model.isUnlocked).accessibilityIdentifier("file.download")
                        if !model.isUnlocked { Text("Unlock to download.").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground) }
                    }
                    #if os(iOS) && !GRANDPARENT_CHAT
                    NSiteFileActions(file: file).appRowTextSize()
                    #endif
                    if let savedDownload {
                        #if os(macOS)
                        Text("Saved \(savedDownload.lastPathComponent) to Downloads.").accessibilityIdentifier("file.saved")
                        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([savedDownload]) }
                        #else
                        Text("Saved \(savedDownload.lastPathComponent) to your chosen location.").accessibilityIdentifier("file.saved")
                        #endif
                    }
                    if let downloadError { Text(downloadError).font(.amb(.footnote)).foregroundStyle(Amb.destructive).accessibilityIdentifier("file.downloadError") }
                    if let url = snapshot.value.cached {
                        Button { preview = url } label: { Label("Preview", systemImage: "eye").appRowTextSize() }.accessibilityIdentifier("file.preview")
                        ShareLink(item: url) { Label("Share or save", systemImage: "square.and.arrow.up").appRowTextSize() }
                        #if os(macOS)
                        Button { MacFiles.saveCopy(of: url, suggestedName: file.displayName) } label: { Label("Save As…", systemImage: "square.and.arrow.down").appRowTextSize() }
                            .accessibilityIdentifier("file.saveAs")
                        Button { NSWorkspace.shared.open(url) } label: { Label("Open in Default App", systemImage: "arrow.up.forward.app").appRowTextSize() }
                            .accessibilityIdentifier("file.openExternally")
                        #endif
                    }
                } footer: {
                    #if os(macOS)
                    Text("Download saves a checked copy in Downloads. Existing files are kept.")
                    #else
                    Text("Download checks the file, then lets you choose where to save it.")
                    #endif
                }
            } else if snapshot.loaded {
                Text("This file is not on this \(Device.name).").foregroundStyle(Amb.mutedForeground).appRowTextSize()
            }
        }
        .groupedList()
        .tabletReadingWidth()
        .scrollContentBackground(.hidden)
        .background(Amb.canvas)   // grouped rows (white) on the recessed surface
        .fixtureLabel()
        .navigationTitle("File")
        .inlineTitle()
        .quickLookPreview($preview)
        .task { start() }
        .onDisappear { downloadTask?.cancel() }
        #if os(iOS)
        .sheet(isPresented: $choosingDestination) { if let diskExport { DiskExport(source: diskExport) } }
        #endif
        .fileExporter(isPresented: $exporting, document: exportFile, contentType: .data,
                      defaultFilename: snapshot.value.file?.displayName ?? "file") { result in
            switch result {
            case .success(let url): savedDownload = url
            case .failure(let error): downloadError = "Could not save: \(error.localizedDescription). Try Download again."
            }
            exportFile = nil
        }
    }

    private func beginDownload(_ file: FileRecord) {
        guard !downloading else { return }
        downloading = true
        downloadError = nil
        savedDownload = nil
        downloadTask = Task { @MainActor in
            defer { downloading = false; downloadTask = nil }
            // Cancelling the foreground waiter releases its engine slot, even for an unresponsive transport.
            let operation = Task { try await model.fileForExport(file, in: workspace) }
            // A sparse listing can represent a large transfer. Keep the verified
            // cache file on disk through export even when its size was unknown.
            let useDisk = file.sizeBytes.map { $0 > TransferQueue.threshold } ?? true
            let deadline = Task { try? await Task.sleep(for: .seconds(useDisk ? 7200 : 120)); if !Task.isCancelled { operation.cancel() } }
            defer { deadline.cancel() }
            do {
                let source = try await withTaskCancellationHandler { try await operation.value } onCancel: { operation.cancel() }
                try Task.checkCancellation()
                #if os(macOS)
                let destination = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
                savedDownload = try await Task.detached { try DownloadCopy.save(source, name: file.displayName, directory: destination) }.value
                #else
                if useDisk {
                    diskExport = source
                    choosingDestination = true
                    return
                }
                let bytes = try await Task.detached { try Data(contentsOf: source) }.value
                try Task.checkCancellation()
                exportFile = BrowserDownloadFile(bytes: bytes)
                exporting = true
                #endif
            } catch is CancellationError {
                downloadError = "Download cancelled or timed out. Try Download again."
            } catch {
                downloadError = "Could not save download: \(error.localizedDescription). Try Download again."
            }
        }
    }

    private func start() {
        let w = workspace.id, id = fileId, store = store, cache = model.fileCache
        snapshot.start(store: store, matches: { $0.workspaceId == w && [.files, .channels].contains($0.table) }) {
            let file = try await store.reader.file(workspaceId: w, id: id)
            return FileDetailSnapshot(file: file, cached: file.flatMap { cache?.cached($0) }, choice: try await scopeChoice(store, w))
        }
    }
}

// MARK: Upload

struct UploadSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let workspace: WorkspaceRecord
    let choice: ScopeChoice
    let context: WorkContext
    var dropped: [NSItemProvider] = []
    @State private var channelId: String?
    @State private var photo: PhotosPickerItem?
    @State private var importing = false
    @State private var message: String?
    @State private var working = false

    var body: some View {
        NavigationStack {
            Form {
                Picker("Channel", selection: $channelId) {
                    ForEach(choice.channels(in: context)) { Text("#\(choice.channelName($0.id) ?? "Channel")").tag(Optional($0.id)) }
                }
                .accessibilityIdentifier("upload.channel")
                Section {
                    if !dropped.isEmpty {
                        Button("Upload dropped files (\(dropped.count))") {
                            Task {
                                var urls = [URL]()
                                for provider in dropped {
                                    if let data = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                                       let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL { urls.append(url) }
                                }
                                if urls.count == dropped.count { await stageFiles(urls) }
                                else { message = "Could not open dropped files. Use the file picker." }
                            }
                        }
                    }
                    PhotosPicker(selection: $photo, matching: .images) { Label("Photo", systemImage: "photo.on.rectangle") }
                        .accessibilityIdentifier("upload.photo")
                    Button { importing = true } label: { Label("File from Files", systemImage: "folder") }.accessibilityIdentifier("upload.file")
                } footer: {
                    Text("Photos are converted to PNG without location or camera metadata. Uploads wait on this \(Device.name) until they reach Tower.")
                }
                if working { ProgressView() }
                if let message { Text(message).foregroundStyle(Amb.destructive) }
            }
            .navigationTitle("Upload")
            .inlineTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onAppear { channelId = channelId ?? context.channelId ?? choice.channels(in: context).first?.id }
            .onChange(of: photo) { _, item in if let item { Task { await stagePhoto(item) } } }
            .disabled(working)
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { Task { await stageFiles(urls) } }
            }
        }
    }

    private func stagePhoto(_ item: PhotosPickerItem) async {
        working = true
        defer { working = false }
        guard let data = try? await item.loadTransferable(type: Data.self) else { message = "That photo could not be read."; return }
        let png: Data
        do { png = try await Task.detached { try ImagePrivacy.strippedPNG(data) }.value }
        catch { message = "That photo could not be converted."; return }
        let name = "Photo \(Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))).png".replacingOccurrences(of: ":", with: "-")
        enqueue(bytes: png, name: name, type: "image/png")
    }

    private func stageFiles(_ urls: [URL]) async {
        guard !working, let channelId else { return }
        working = true
        defer { working = false }
        let queue = model.transferQueue, staging = model.staging
        var failed = [String]()
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                guard model.staging == staging, model.transferQueue === queue else { throw CancellationError() }
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey, .isRegularFileKey])
                guard values.isRegularFile == true, let size = values.fileSize else { throw ComposerUploadError.unreadable }
                let type = values.contentType?.preferredMIMEType ?? "application/octet-stream"
                if size > TransferQueue.threshold {
                    guard let queue else { throw ComposerUploadError.tooLarge }
                    try await queue.enqueue(url, channel: channelId, name: url.lastPathComponent, type: type)
                } else {
                    guard size <= TowerAPI.maxDownloadBytes, let staging else { throw ComposerUploadError.tooLarge }
                    let staged = UUID().uuidString.lowercased()
                    let target = staging.appendingPathComponent(staged)
                    try await Task.detached { try FileManager.default.copyItem(at: url, to: target) }.value
                    let payload: [String: any Sendable] = ["channel_id": channelId, "staged": staged, "content_type": type,
                                                          "file_name": url.lastPathComponent, "display_name": url.lastPathComponent]
                    guard model.staging == staging, model.submit(WriteIntent(kind: .fileUpload, targetId: channelId, payload: payload), in: workspace) else {
                        try? FileManager.default.removeItem(at: target)
                        throw CancellationError()
                    }
                }
            } catch { failed.append(url.lastPathComponent) }
        }
        if failed.isEmpty { dismiss() }
        else { message = "Could not queue " + failed.joined(separator: ", ") }
    }

    private func enqueue(bytes: Data, name: String, type: String) {
        guard let channelId, let staging = model.staging else { return }
        let staged = UUID().uuidString.lowercased()
        do { try bytes.write(to: staging.appendingPathComponent(staged), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
        catch { message = error.localizedDescription; return }
        let payload: [String: any Sendable] = ["channel_id": channelId, "staged": staged, "content_type": type, "file_name": name, "display_name": name]
        if model.submit(WriteIntent(kind: .fileUpload, targetId: channelId, payload: payload), in: workspace) { dismiss() }
    }
}

/// Every channel, chat and personal pin File route opens the same saved artefact.
struct FileArtefactView: View {
    @Environment(\.macThreadArtefactTab) private var threadTab
    #if os(macOS)
    @Environment(\.macArtefactSession) private var macSession
    #endif
    @Environment(AppModel.self) private var model
    let file: FileRecord
    let type: ArtefactType
    let workspace: WorkspaceRecord
    @State private var session: BoardSession?
    @State private var error: String?

    @State private var exportingOriginal = false
    var body: some View {
        VStack(spacing: 0) {
            if let session {
                BoardNotices(session: session).padding(8)
                BoardEditorPanel(session: session)
            } else if type == .html {
                DirectHTMLFileView(file: file, workspace: workspace)
            } else if let error { EmptyNote(title: "Artefact unavailable", systemImage: "lock", detail: error) }
            else { ProgressView("Loading artefact…").frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .onChange(of: file.displayName, initial: true) { _, name in
            threadTab?.title = name
            #if os(macOS)
            macSession?.window?.title = "\(name) — \(workspace.label)"
            #endif
        }
        .onChange(of: session?.key, initial: true) { _, _ in
            threadTab?.icon = type.icon
            if let session {
                threadTab?.checkpoint = { await session.controller.checkpoint() }
                threadTab?.validate = { await session.controller.matchesChatRevision($0) }
                #if os(macOS)
                threadTab?.prepare = { try await session.controller.prepareChatRevision() }
                #else
                threadTab?.prepare = { try await session.controller.prepareChatRevision(preservingRecovery: true) }
                #endif
            }
            #if os(macOS)
            macSession?.checkpoint = { [weak session] in await session?.controller.checkpoint() ?? true }
            #endif
        }
        #if os(iOS)
        .onChange(of: session?.state, initial: true) { _, state in
            if let state {
                threadTab?.revisionLabel = state.viewingVersionId.isEmpty ? "v\(state.baseVersionNumber)" : "v\(state.viewingVersionNumber) · Read-only · Pinned"
            }
        }
        #endif
        .sheet(isPresented: $exportingOriginal) {
            if let store = model.store {
                NavigationStack {
                    FileDetailView(fileId: file.id, workspace: workspace, store: store, renderArtefact: false)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { exportingOriginal = false } } }
                }.frame(minWidth: 320, minHeight: 400)
            }
        }
        .navigationTitle(file.displayName)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Download or share original", systemImage: "square.and.arrow.up") { exportingOriginal = true }
                    .disabled(!model.canRead).accessibilityIdentifier("artefact.export")
                if let session { BoardStatusPill(state: session.state); BoardMenu(session: session) }
                Button {
                    model.setPinned(!model.pins.value.isPinned(.file, file.id), type: .file, id: file.id, in: workspace)
                } label: { Image(systemName: model.pins.value.isPinned(.file, file.id) ? "pin.fill" : "pin") }
                .accessibilityLabel("Pin artefact").disabled(!model.isUnlocked)
            }
        }
        .task(id: [file.id, String(model.canRead), model.selectedWorkspaceBoundary?.id ?? ""]) {
            session = nil; error = nil
            guard let sync = model.sync, let connection = model.connection, model.canRead else { error = "Unlock to open this artefact."; return }
            let boundary = model.selectedWorkspaceBoundary
            do {
                if type == .whiteboard {
                    let reference = try await sync.artefactBoard(connection, workspace, fileId: file.id)
                    guard boundary == model.selectedWorkspaceBoundary, model.canRead else { return }
                    session = model.boardSession(reference, title: file.displayName, in: workspace)
                }
            } catch { self.error = error.localizedDescription }
        }
        .onChange(of: model.canRead) { _, canRead in if !canRead { session = nil; error = "Unlock to open this artefact." } }
    }
}

struct HTMLSourceSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let file: FileRecord
    let workspace: WorkspaceRecord
    /// Bound to the exact connection and workspace boundary that opened the sheet.
    @State private var editing: HTMLSourceEditing?
    @State private var confirmLegacy = false
    private var canWrite: Bool {
        let row = (try? JSONSerialization.jsonObject(with: file.raw)) as? [String: Any]
        return model.isUnlocked && row?["can_write"] as? Bool == true
    }
    var body: some View {
        NavigationStack {
            Group {
                if let editing { content(editing) } else { ProgressView() }
            }
            .padding()
            .navigationTitle("HTML source & history")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save revision") { Task { if await editing?.save() == true { dismiss() } } }
                        .disabled(!(editing?.canSave ?? false) || !canWrite)
                }
            }
            .task { await open() }
            .onDisappear { editing?.persist() }
        }
        .frame(minWidth: 300, minHeight: 400)
        .interactiveDismissDisabled(editing?.busy ?? false)
        .confirmationDialog("Load the older draft for review?", isPresented: $confirmLegacy, titleVisibility: .visible) {
            Button("Load draft for review") { editing?.reviewLegacy() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This replaces the source currently in the editor. The older file did not record which application owned it. Verify its content before publishing.") }
    }

    @ViewBuilder private func content(_ editing: HTMLSourceEditing) -> some View {
        @Bindable var editing = editing
        VStack {
            Picker("Version", selection: Binding(get: { editing.selected }, set: { editing.select($0) })) {
                ForEach(editing.versions) { Text("Version \($0.number)").tag($0.id) }
            }.disabled(editing.busy || !editing.historyLoaded || (editing.ready && editing.dirty))
            Text("Viewing an older version loads its source as a draft. Save publishes a new revision.")
                .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
            if editing.historyLoading && editing.recoveredLocal {
                Label("Checking saved versions… your recovered source can be read, copied and edited meanwhile.", systemImage: "clock")
                    .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                    .accessibilityIdentifier("htmlsource.recovery.checking")
            }
            // Plain text only: recovered source is never rendered or executed here.
            TextEditor(text: $editing.source).font(.amb(.body, design: .monospaced)).disabled(!editing.ready || editing.busy || !canWrite)
                .accessibilityIdentifier("htmlsource.editor")
            if let message = editing.message { Text(message).foregroundStyle(Amb.warning).padding(8) }
            if editing.historyFailed {
                Button("Retry loading versions") { Task { await editing.loadHistory() } }.disabled(editing.historyLoading)
                    .accessibilityIdentifier("htmlsource.history.retry")
            }
            if editing.legacyRecovery != nil {
                Button("Review older recovery draft…") { confirmLegacy = true }.disabled(!editing.ready || editing.busy)
                Text("An older draft for this connection and File has no saved application boundary. Review it before saving; its original copy is kept.").font(.amb(.caption))
            }
            if editing.ready && editing.dirty {
                Text("Your draft is kept on close. Save before browsing another revision.").font(.amb(.caption))
                Button("Keep draft on latest revision…") { Task { await editing.rebase() } }.disabled(editing.busy || !canWrite)
            }
        }
    }

    private func open() async {
        guard editing == nil, let sync = model.sync, let connection = model.connection, model.selectedWorkspaceId == workspace.id,
              let boundary = model.selectedWorkspaceBoundary else { return }
        let fileId = file.id, title = file.displayName, workspace = workspace, model = model
        let store = HTMLSourceDraftStore(directory: BoardRegistry.draftsDirectory(connection.id, dataDirectory: model.fixture?.directory),
                                         boundary: boundary, fileId: fileId, allowLegacy: model.fixture == nil)
        let loader = HTMLSourceEditing.Loader(
            history: { try await sync.htmlHistory(connection, workspace, fileId: fileId) },
            source: { try await sync.htmlSource(connection, workspace, fileId: fileId, version: $0) },
            save: { base, source in try await sync.saveHTML(connection, workspace, fileId: fileId, base: base, source: source, title: title) })
        let created = HTMLSourceEditing(store: store, loader: loader,
            current: { model.connection?.id == connection.id && model.selectedWorkspaceId == workspace.id && model.selectedWorkspaceBoundary == boundary && model.canRead },
            canPersist: { model.isUnlocked && model.connection?.id == connection.id && model.selectedWorkspaceId == workspace.id && model.selectedWorkspaceBoundary == boundary })
        editing = created
        await created.open()
    }
}

struct TransferButton: View {
    @Environment(AppModel.self) private var model
    @State private var showing = false
    var body: some View {
        if let queue = model.transferQueue, model.isUnlocked {
            let count = queue.items.filter { $0.state != .completed }.count
            Button { showing = true } label: {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up.arrow.down.circle")
                    if count > 0 { Text(String(count)).monospacedDigit() }
                }
            }
            .accessibilityLabel("Transfers, \(count) pending")
            .help("Transfers")
            .sheet(isPresented: $showing) { TransferPanel(queue: queue) }
        }
    }
}

private struct TransferPanel: View {
    @Bindable var queue: TransferQueue
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Files and recordings") {
                    meter(queue.items)
                    Toggle("Wi-Fi only for new upload parts", isOn: $queue.wifiOnly)
                }
                ForEach(queue.items) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Label(item.name, systemImage: item.downloadId == nil ? "arrow.up.circle" : "arrow.down.circle").lineLimit(2)
                        meter([item])
                        if queue.activeRecording != item.id, let copy = queue.recordingCopy(item) {
                            ShareLink(item: copy) { Label("Save recording copy", systemImage: "square.and.arrow.up") }
                            if let status = item.transcription {
                                Text("Transcription · " + status).font(.caption)
                                HStack {
                                    Button("Check status") { Task { await queue.checkTranscript(item.id) } }
                                    Button("Remove local recording", role: .destructive) { queue.removeRecordingCopy(item.id) }
                                }.buttonStyle(.bordered)
                            }
                        }
                        if item.discardingBackup {
                            Text(item.issue ?? "Cancelling private backup…").font(.caption)
                        } else if item.isDraft {
                            Text(item.issue ?? "Private draft · Open the original conversation’s microphone to review or discard.").font(.caption)
                        } else {
                            HStack {
                                Text(item.issue ?? item.state.rawValue.capitalized).font(.caption)
                                Spacer()
                                if item.state == .paused || item.state == .failed || item.state == .retrying {
                                    Button(item.state == .paused ? "Resume" : "Retry") { queue.resume(item.id) }
                                } else if item.canStop {
                                    Button("Pause") { queue.pause(item.id) }
                                }
                                if item.canStop { Button("Cancel", role: .destructive) { queue.cancel(item.id) } }
                            }.buttonStyle(.bordered)
                        }
                    }.padding(.vertical, 5)
                }
            }
            .navigationTitle("Transfers")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button("Clear finished") { queue.clearFinished() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }

    private func meter(_ items: [TransferItem]) -> some View {
        let done = items.reduce(0) { $0 + $1.confirmed }
        let total = items.reduce(0) { $0 + $1.size }
        let rate = items.reduce(0.0) { $0 + $1.speed }
        return VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: Double(done), total: Double(max(total, 1)))
            Text(byteLabel(done) + " of " + byteLabel(total) + " confirmed").font(.caption)
            if rate > 0 && total > done {
                Text(byteLabel(Int(rate)) + "/s · " + Duration.seconds(Double(total - done) / rate).formatted(.time(pattern: .minuteSecond)) + " left")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

import AVKit

/// AVFoundation sees only a synthetic address. Streamed ranges require authorization on each read.
@MainActor final class MediaLoader: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
    let resource: ScreeningMedia
    let type: String
    private var requests = [ObjectIdentifier: Task<Void, Never>]()
    private(set) var player: AVPlayer!

    init(resource: ScreeningMedia, type: String) {
        self.resource = resource
        self.type = UTType(mimeType: type)?.identifier ?? UTType.data.identifier
        super.init()
        let asset = AVURLAsset(url: URL(string: "ambulando-media://local/asset")!)
        asset.resourceLoader.setDelegate(self, queue: .main)
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
    }
    func stop() {
        player.pause()
        for task in requests.values { task.cancel() }
        requests.removeAll()
    }
    func resourceLoader(_ loader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        requests.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }
    func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        let key = ObjectIdentifier(request)
        requests[key] = Task { @MainActor in
            defer { requests[key] = nil }
            do {
                if let info = request.contentInformationRequest {
                    info.contentType = type
                    info.contentLength = Int64(resource.size)
                    info.isByteRangeAccessSupported = true
                }
                if let data = request.dataRequest {
                    var cursor = Int(max(data.currentOffset, data.requestedOffset))
                    guard cursor >= 0, cursor <= resource.size else { throw URLError(.badServerResponse) }
                    let end = data.requestsAllDataToEndOfResource ? resource.size :
                        Int(data.requestedOffset) + min(resource.size - Int(data.requestedOffset), data.requestedLength)
                    while cursor < end {
                        let upper = min(end, cursor + (1 << 20))
                        let chunk = try await resource.read(cursor..<upper)
                        try Task.checkCancellation()
                        data.respond(with: chunk)
                        cursor = upper
                    }
                }
                if !Task.isCancelled { request.finishLoading() }
            } catch { if !Task.isCancelled { request.finishLoading(with: URLError(.cannotLoadFromNetwork)) } }
        }
        return true
    }
}

/// Host video surface. On macOS SwiftUI's VideoPlayer subclasses AVKit's AVPlayerView without referencing it, so the
/// linker drops AVKit and the view fails at runtime; using AVPlayerView directly keeps AVKit linked.
struct HostVideoView: View {
    let player: AVPlayer
    var body: some View {
        #if os(macOS)
        Representable(player: player)
        #else
        VideoPlayer(player: player)
        #endif
    }
    #if os(macOS)
    private struct Representable: NSViewRepresentable {
        let player: AVPlayer
        func makeNSView(context: Context) -> AVPlayerView {
            let view = AVPlayerView(); view.controlsStyle = .inline; view.showsFullScreenToggleButton = true; view.player = player; return view
        }
        func updateNSView(_ view: AVPlayerView, context: Context) { if view.player !== player { view.player = player } }
        static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player = nil }
    }
    #endif
}

struct TransferPlayer: View {
    let file: FileRecord
    @Environment(AppModel.self) private var model
    @State private var loader: MediaLoader?
    static func supports(_ file: FileRecord) -> Bool {
        (file.sizeBytes ?? 0) > TransferQueue.threshold &&
            (file.contentType?.hasPrefix("video/") == true || file.contentType?.hasPrefix("audio/") == true)
    }
    var body: some View {
        #if os(macOS)
        if let queue = model.transferQueue {
            MacStreamPlayer(file: file, queue: queue)
                .id([file.workspaceId, file.id, file.storageObjectId, file.sha256])
                .id(ObjectIdentifier(queue))
        }
        #else
        Group {
            if let loader {
                HostVideoView(player: loader.player).frame(minHeight: 210)
            } else {
                Button("Stream media", systemImage: "play.circle") {
                    if let resource = try? model.transferQueue?.media(file) {
                        loader = MediaLoader(resource: .stream(resource), type: file.contentType ?? "")
                        loader?.player.play()
                    }
                }
            }
        }
        .onDisappear { loader?.stop(); loader = nil }
        .onChange(of: file.storageObjectId) { loader?.stop(); loader = nil }
        #endif
    }
}

#if os(iOS)
private struct DiskExport: UIViewControllerRepresentable {
    let source: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [source], asCopy: true)
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
#endif

#if os(macOS)
private struct MacStreamPlayer: View {
    let file: FileRecord
    let queue: TransferQueue
    @State private var attempt: UUID?
    @State private var loader: MediaLoader?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading) {
            if let loader {
                HostVideoView(player: loader.player).frame(minHeight: 210)
                    .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification,
                                                                    object: loader.player.currentItem)) { _ in
                        if self.loader === loader { finish("Playback stopped. Check your connection or download the file.") }
                    }
            } else if attempt != nil {
                ProgressView("Opening media…")
                Button("Cancel") { finish(nil) }
            } else {
                if let failure { Text(failure) }
                Button(failure == nil ? "Stream media" : "Retry stream", systemImage: "play.circle") {
                    failure = nil
                    attempt = UUID()
                }
            }
        }
        .task(id: attempt) {
            guard let attempt else { return }
            do {
                let media = try await queue.playbackMedia(for: file)
                guard self.attempt == attempt, !Task.isCancelled else { return }
                let next = MediaLoader(resource: media, type: file.contentType ?? "")
                loader = next
                next.player.play()
            } catch {
                if self.attempt == attempt, !Task.isCancelled {
                    finish("Couldn’t open this file. Check your connection and file access, then retry or use Download.")
                }
            }
        }
        .task(id: attempt) {
            guard let attempt else { return }
            var lastProgress = ContinuousClock.now
            while self.attempt == attempt, !Task.isCancelled {
                if let player = loader?.player {
                    if player.status == .failed || player.currentItem?.status == .failed {
                        finish("This media couldn’t play. Retry or download it to open in another player.")
                        return
                    }
                    if player.currentItem?.status == .readyToPlay && player.timeControlStatus != .waitingToPlayAtSpecifiedRate {
                        lastProgress = .now
                    }
                }
                if lastProgress.duration(to: .now) >= .seconds(60) {
                    finish("Playback timed out. Check your connection and retry, or use Download.")
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        .onDisappear { finish(nil) }
    }

    private func finish(_ message: String?) {
        attempt = nil
        loader?.stop()
        loader = nil
        failure = message
    }
}
#endif
