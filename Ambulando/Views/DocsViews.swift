import AmbulandoCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: List

struct DocsSnapshot: Sendable, Equatable {
    var docs: [DocRecord] = []
    var files: [FileRecord] = []
    var fileTypes: [String: ArtefactType] = [:]
    var drafts: Set<String> = []
    var creating: [WriteItem] = []
    var choice = ScopeChoice()
}

struct DocumentsView: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore
    /// The shared sidebar context (scope, channel or Home); the list reads and new records are written inside it.
    private var context: WorkContext { model.context }
    private var scopeId: String? { model.context.scopeId }
    @State private var filter = ""
    @State private var snapshot = LiveQuery<DocsSnapshot>(initial: DocsSnapshot())
    @State private var creating = false
    @State private var type: ArtefactType?
    @State private var newType: ArtefactType?
    @AppStorage("docs.list.sort.v1") private var sortJSON = "{}"
    @AppStorage("docs.list.group.v1") private var groupJSON = "{}"

    private var preferenceKey: String { "\(model.connection?.id ?? "")/\(workspace.appNpub)/\(workspace.id)/\(model.identity.npub ?? "")" }
    private func preference(_ json: String) -> String? {
        ((try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any])?[preferenceKey] as? String
    }
    private func save(_ value: String, in json: inout String) {
        var all = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        all[preferenceKey] = value
        if let data = try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys]) { json = String(decoding: data, as: UTF8.self) }
    }

    private var visible: [DocRecord] {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard type == nil || type == .document else { return [] }
        return q.isEmpty ? snapshot.value.docs : snapshot.value.docs.filter { $0.title.lowercased().contains(q) }
    }

    private var visibleFiles: [FileRecord] {
        let q = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return snapshot.value.files.filter { file in
            let kind = snapshot.value.fileTypes[file.id]
            return kind != nil && (type == nil || kind == type) && (q.isEmpty || file.displayName.localizedCaseInsensitiveContains(q))
        }
    }

    private enum Row: Identifiable {
        case document(DocRecord), file(FileRecord)
        var id: String { switch self { case .document(let d): "doc:" + d.id; case .file(let f): "file:" + f.id } }
        var updatedAt: String { switch self { case .document(let d): d.updatedAt; case .file(let f): f.updatedAt } }
    }
    private var rows: [Row] {
        (visible.map(Row.document) + visibleFiles.map(Row.file)).sorted {
            $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt
        }
    }

    var body: some View {
        #if os(macOS)
        macTable
        #else
        phoneList
        #endif
    }

    #if os(macOS)
    private var sortBinding: Binding<MacDocSort> {
        Binding(get: { preference(sortJSON).flatMap(MacDocSort.init(rawValue:)) ?? .updated }, set: { save($0.rawValue, in: &sortJSON) })
    }
    private var groupBinding: Binding<MacDocGrouping> {
        Binding(get: { preference(groupJSON).flatMap(MacDocGrouping.init(rawValue:)) ?? .none }, set: { save($0.rawValue, in: &groupJSON) })
    }

    @Environment(\.pushRoute) private var pushRoute
    private var macTable: some View {
        VStack(spacing: 0) {
            ListHeaderBar {
                MacChannelToolbar(prompt: "Search artefacts", search: $filter, identifier: "docs.search") {
                    AmbTableToolbarMenu(symbol: "line.3.horizontal.decrease", title: "Type", values: [nil] + ArtefactType.allCases.map(Optional.some),
                                        label: { $0?.label ?? "All" }, selection: $type, identifier: "artefacts.type")
                    AmbTableToolbarMenu(symbol: "arrow.up.arrow.down", title: "Sort", values: MacDocSort.allCases, label: \.label, selection: sortBinding, identifier: "docs.sort")
                    AmbTableToolbarMenu(symbol: "rectangle.grid.1x2", title: "Group", values: MacDocGrouping.allCases, label: \.label, selection: groupBinding, identifier: "docs.group")
                } action: {
                    Menu {
                        Button("Document") { creating = true }
                        Button("Whiteboard") { newType = .whiteboard }
                        Button("HTML") { newType = .html }
                    } label: { ChannelActionLabel(title: "New artefact") }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("New artefact").accessibilityIdentifier("docs.new")
                }
            }
            MacDocList(workspace: workspace, snapshot: snapshot.value, search: filter, type: type, sort: sortBinding.wrappedValue,
                       grouping: groupBinding.wrappedValue, sortBinding: sortBinding)
                .overlay {
                    if snapshot.loaded && visible.isEmpty && visibleFiles.isEmpty && snapshot.value.creating.isEmpty {
                        EmptyNote(title: filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && type == nil ? "No artefacts" : "No matching artefacts", systemImage: "doc.text", detail: model.isUnlocked ? "Documents, whiteboards and HTML in this scope appear here." : "Unlock to load documents.")
                    }
                }
        }
        .navigationTitle("Artefacts")
        .sheet(item: $newType) { kind in
            ArtefactCreateSheet(type: kind, workspace: workspace, choice: snapshot.value.choice, context: context, openHTML: { file in
                pushRoute(WorkRoute.file(workspaceId: workspace.id, fileId: file.id))
            })
        }
        .sheet(isPresented: $creating) { DocumentCreateSheet(workspace: workspace, choice: snapshot.value.choice, context: context) }
        .refreshable { model.openDocs(workspace, scopeId: scopeId, force: true); model.openFiles(workspace, scopeId: scopeId, force: true) }
        .task(id: model.context) { start(); model.openDocs(workspace, scopeId: scopeId); model.openFiles(workspace, scopeId: scopeId) }
        .onChange(of: model.identity) { _, state in if case .unlocked = state { model.openDocs(workspace, scopeId: scopeId); model.openFiles(workspace, scopeId: scopeId) } }
    }
    #endif

    private var phoneList: some View {
        List {
            ForEach(snapshot.value.creating) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.string("title") ?? item.string("display_name") ?? "Artefact").font(.amb(.subheadline).weight(.semibold))
                    WriteStatusLine(item: item, label: "New artefact")
                }
            }
            ForEach(rows) { row in
                switch row {
                case .file(let file):
                WorkRecordLink(route: WorkRoute.file(workspaceId: workspace.id, fileId: file.id)) {
                    VStack(alignment: .leading, spacing: 3) {
                        Label(file.displayName, systemImage: snapshot.value.fileTypes[file.id]?.icon ?? "doc")
                        HStack(spacing: 6) {
                            if let channel = snapshot.value.choice.channelName(file.channelId) { Text("#\(channel)") }
                            Text(ChatTime.label(file.updatedAt))
                        }.font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                    }
                }
                .accessibilityIdentifier("artefact.\(file.id)")
                case .document(let doc):
                WorkRecordLink(route: WorkRoute.doc(workspaceId: workspace.id, docId: doc.id)) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Image(systemName: "doc.text").foregroundStyle(Amb.primaryText)
                            Text(doc.title).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground).lineLimit(2)
                        }
                        HStack(spacing: 6) {
                            if let channel = snapshot.value.choice.channelName(doc.channelId) { Text("#\(channel)") }
                            Text(ChatTime.label(doc.updatedAt))
                            if snapshot.value.drafts.contains(doc.id) { Label("Unsaved edits", systemImage: "pencil.circle").foregroundStyle(Amb.warning) }
                        }
                        .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                    }
                }
                .accessibilityIdentifier("doc.\(doc.title)")
                }
            }
        }
        .groupedList()
        .scrollContentBackground(.hidden)
        .searchable(text: $filter, placement: .drawer, prompt: "Filter artefacts")
        .overlay {
            if snapshot.loaded && visible.isEmpty && visibleFiles.isEmpty && snapshot.value.creating.isEmpty {
                EmptyNote(title: filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && type == nil ? "No artefacts" : "No matching artefacts", systemImage: "doc.text", detail: model.isUnlocked ? "Documents, whiteboards and HTML in this scope appear here." : "Unlock to load documents.")
            }
        }
        .navigationTitle("Artefacts")
        .safeAreaInset(edge: .top, spacing: 0) {
            ListHeaderBar {
                Picker("Type", selection: $type) {
                    Text("All types").tag(Optional<ArtefactType>.none)
                    ForEach(ArtefactType.allCases) { Text($0.label).tag(Optional($0)) }
                }
                .accessibilityIdentifier("artefacts.type")
                Spacer()
                Menu {
                    Button("Document") { creating = true }
                    Button("Whiteboard") { newType = .whiteboard }
                    Button("HTML") { newType = .html }
                } label: { Image(systemName: "plus.circle.fill").font(.amb(.title2)) }
                    .accessibilityLabel("New artefact").accessibilityIdentifier("docs.new")
            }
        }
        .sheet(item: $newType) { kind in ArtefactCreateSheet(type: kind, workspace: workspace, choice: snapshot.value.choice, context: context) }
        .sheet(isPresented: $creating) { DocumentCreateSheet(workspace: workspace, choice: snapshot.value.choice, context: context) }
        .refreshable { model.openDocs(workspace, scopeId: scopeId, force: true); model.openFiles(workspace, scopeId: scopeId, force: true) }
        .task(id: model.context) { start(); model.openDocs(workspace, scopeId: scopeId); model.openFiles(workspace, scopeId: scopeId) }
        .onChange(of: model.identity) { _, state in if case .unlocked = state { model.openDocs(workspace, scopeId: scopeId); model.openFiles(workspace, scopeId: scopeId) } }
    }

    private func start() {
        let w = workspace.id, context = context, store = store, connection = model.connection?.id ?? ""
        snapshot.start(store: store, matches: { ($0.workspaceId == w && [.files, .docs, .docDrafts, .writes, .channels, .scopes, .members].contains($0.table)) || $0.table == .profiles }) {
            async let docs = store.reader.docs(workspaceId: w, context: context)
            async let files = store.reader.files(workspaceId: w, context: context)
            async let drafts = store.reader.docDraftIds(connectionId: connection, workspaceId: w)
            async let writes = store.reader.writes(connectionId: connection, workspaceId: w)
            async let choice = scopeChoice(store, w)
            let classified = try await files.compactMap { file in ArtefactType.file(file).map { (file, $0) } }
            return DocsSnapshot(docs: try await docs, files: classified.map { $0.0 }, fileTypes: Dictionary(uniqueKeysWithValues: classified.map { ($0.0.id, $0.1) }), drafts: try await drafts, creating: try await writes.filter { $0.kind == .docCreate || ($0.kind == .fileUpload && $0.payloadObject["metadata"] != nil) },
                                choice: try await choice)
        }
    }
}

struct DocumentCreateSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let workspace: WorkspaceRecord
    let choice: ScopeChoice
    let context: WorkContext
    var sourceThread: ChatTarget? = nil
    @State private var title = ""
    @State private var text = ""
    @State private var channelId: String?
    @State private var error: String?
    @State private var saving = false

    @FocusState private var titleFocused: Bool

    private var canCreate: Bool { !saving && model.isUnlocked && !title.trimmingCharacters(in: .whitespaces).isEmpty && channelId != nil }

    var body: some View {
        AmbFormSheet(
            title: "New document", confirmTitle: "Create", confirmEnabled: canCreate, working: saving, error: error,
            confirmIdentifier: "newdoc.create", width: 520, onCancel: { dismiss() }, onConfirm: create
        ) {
            AmbFormTextField(label: "Title", text: $title, identifier: "newdoc.title", focus: $titleFocused)
            AmbFormRow(label: "Channel") {
                Picker("Channel", selection: $channelId) {
                    ForEach(choice.channels(in: context)) { Text("#\(choice.channelName($0.id) ?? "Channel")").tag(Optional($0.id)) }
                }.disabled(sourceThread != nil || saving)
            }
            AmbFormSection(title: "Text") {
                ContentTextEntry(text: $text, placeholder: "Document text", workspace: workspace, field: "newdoc", multilineEditor: true).frame(minHeight: 160).accessibilityIdentifier("newdoc.text")
                    .ambFormEditorBox()
            }
        }
        .onAppear {
            channelId = sourceThread?.channelId ?? channelId ?? context.channelId ?? choice.channels(in: context).first?.id
            #if os(macOS)
            titleFocused = true
            #endif
        }
    }

    /// The body is built in the web format and staged on the device; the write queue uploads it and creates the record.
    private func create() {
        guard canCreate, let channelId, let staging = model.staging else { return }
        guard !UploadToken.contains(in: text) else { error = ComposerUploadError.unresolved.localizedDescription; return }
        let capturedText = text, clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        saving = true; error = nil
        Task {
            defer { saving = false }
            do {
                let metadata = try await model.goalCreationMetadata(source: sourceThread, workspace: workspace, channelId: channelId)
                let created = DocumentBody.newDocument(text: capturedText)
                let name = UUID().uuidString.lowercased() + ".document.json"
                try created.bytes.write(to: staging.appendingPathComponent(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                var payload: [String: any Sendable] = ["channel_id": channelId, "title": clean, "staged": name, "content_type": created.contentType,
                    "file_name": String(clean.prefix(60)) + ".document.json"]
                if !metadata.isEmpty { payload["metadata"] = metadata }
                if model.submit(WriteIntent(kind: .docCreate, targetId: channelId, payload: payload), in: workspace) { dismiss() }
                else { try? FileManager.default.removeItem(at: staging.appendingPathComponent(name)); error = "The document could not be queued. Reopen the form in the original workspace." }
            } catch { self.error = GoalsModel.message(error) }
        }
    }
}

// MARK: Reader

struct DocumentSnapshot: Sendable, Equatable {
    var doc: DocRecord?
    var blocks: [RenderBlock] = []
    var spans: [DocumentTextSpan] = []
    var hasBody = false
    var editable = false
    var readOnlyReason: String?
    var draft: DocDraft?
    var comments: [CommentRecord] = []
    var pendingComments: [WriteItem] = []
    var people = PeopleDirectory()
    var names: [String: String] = [:]
    var choice = ScopeChoice()
    /// Current titles of every page saved here (id → title): wiki links show these, and the editor page is given them.
    var titles: [String: String] = [:]
}

/// A document opens in the user’s preferred mode, with comments in a sheet on iPhone/iPad
/// and beside the page on Mac. Unset preferences open in View.
struct DocumentView: View {
    @State private var threadVersions: [DocumentVersion] = []
    @State private var threadVersion: DocumentVersion?
    @State private var threadVersionError: String?
    @Environment(\.macThreadArtefactTab) private var threadTab
    #if os(macOS)
    @Environment(\.macDocumentSession) private var macSession
    @State private var macSurfaceId = UUID()
    private var windowScopeActive: Bool {
        guard let macSession else { return true }
        return model.isUnlocked && model.identity.npub == macSession.key.signer && model.connection?.id == macSession.key.connection &&
            model.connection?.signerNpub == macSession.key.signer && model.selectedWorkspaceId == workspace.id &&
            model.selectedWorkspace?.appNpub == workspace.appNpub
    }
    #endif
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    let docId: String
    let workspace: WorkspaceRecord
    let store: LocalStore
    @State private var snapshot = LiveQuery<DocumentSnapshot>(initial: DocumentSnapshot())
    @State private var wiki: WikiLinkController
    @State private var editor: DocEditorModel?
    @State private var showingComments = false
    @State private var commentsExpanded = true
    @State private var commentFilter = "open"
    @State private var automaticEditing = true
    @State private var openingEditor: Task<Void, Never>?
    @State private var openingGeneration = UUID()
    /// Edit access is being checked for longer than a moment: the reader says so and offers Cancel.
    @State private var openingSlow = false
    /// This device's unsaved draft as read-only text while edit access is checked (nothing is editable or published).
    @State private var openingPreview: String?
    @State private var comment = ""
    @State private var anchor: DocumentAnchor?
    @State private var replyTo: CommentRecord?
    @State private var revealed: DocumentAnchor?
    @State private var revealRevision = 0
    @Environment(\.dismiss) private var dismiss
    @State private var actionsBusy = false
    @State private var actionMessage: String?
    @State private var lifecycleTarget: DocRecord?
    @State private var confirmDelete = false
    @State private var confirmArchive = false
    @State private var exportData: BrowserDownloadFile?
    @State private var exportType: UTType = .data
    @State private var exportName = "document"
    @State private var exporting = false
    @State private var historyOpen = false
    @State private var historyLoading = false
    @State private var historyError: String?
    @State private var history: [DocumentVersion] = []

    init(docId: String, workspace: WorkspaceRecord, store: LocalStore) {
        self.docId = docId; self.workspace = workspace; self.store = store
        _wiki = State(initialValue: WikiLinkController(workspace: workspace, sourceDocId: docId, store: store))
    }

    @ViewBuilder private var threadReader: some View {
            ZStack {
                actionReader.opacity(threadVersion == nil ? 1 : 0).allowsHitTesting(threadVersion == nil)
                    .accessibilityHidden(threadVersion != nil)
                if let version = threadVersion, let bytes = version.bytes {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Historical v\(version.rowVersion) · Read-only · Pinned").font(.amb(.caption))
                            Text(version.title).font(.amb(.title2))
                            RichBlocksView(blocks: DocumentRender.blocks(DocumentBody(bytes: bytes, contentType: version.contentType)), style: .document, workspace: workspace)
                        }.padding()
                    }.id(version.rowVersion)
                }
            }
    }
    @ViewBuilder private var threadRevisionControls: some View {
                if threadTab != nil {
                    HStack {
                        Menu(threadVersion.map { "v\($0.rowVersion) · Read-only · Pinned" } ?? "Current editor") {
                            Button("Current editor") { threadVersion = nil }
                            ForEach(threadVersions) { version in
                                Button("v\(version.rowVersion) · \(version.title)") { threadVersion = version }
                                    .disabled(version.bytes == nil)
                            }
                        }
                        Button("Refresh revisions") {
                            Task {
                                do {
                                    guard let saver = model.saver, let c = model.connection else { return }
                                    threadVersions = try await saver.versions(c, workspace, docId: docId)
                                    threadVersionError = nil
                                } catch { threadVersionError = error.localizedDescription }
                            }
                        }
                        if let threadVersionError { Text(threadVersionError).font(.amb(.caption)) }
                    }
                }
    }
    #if os(iOS)
    private func updateThreadRevisionLabel() {
        if let version = threadVersion { threadTab?.revisionLabel = "v\(version.rowVersion) · Read-only · Pinned" }
        else if let version = editor?.localBaseVersion ?? snapshot.value.doc?.rowVersion { threadTab?.revisionLabel = "v\(version)" }
    }
    #endif
    private func registerThreadTab() {
            threadTab?.detach = { editor?.detachFromThread() }
            threadTab?.reattach = { editor?.resumeAfterThreadReattach() }
            threadTab?.saveSource = {
                if let openingEditor { await openingEditor.value }
                if let editor {
                    guard await editor.checkpoint() else { throw ArtefactChatContext.ContextError.unresolved }
                    if editor.dirty || editor.automaticPublishingHeld {
                        guard await editor.save() else { throw ArtefactChatContext.ContextError.unresolved }
                    }
                } else if snapshot.value.draft != nil {
                    // Do not claim that recovery was saved while it has not been opened for review.
                    throw ArtefactChatContext.ContextError.unresolved
                }
            }
            threadTab?.validate = { reference in
                let current = threadVersion.map { String($0.rowVersion) } ?? editor?.localBaseVersion.map(String.init) ?? snapshot.value.doc.map { String($0.rowVersion) }
                return current == reference.revision && editor?.dirty != true
            }
            threadTab?.checkpoint = {
                if let openingEditor { await openingEditor.value }
                guard let editor else { return true }
                guard await editor.checkpoint() else { return false }
                return await editor.persistReview()
            }
            threadTab?.prepare = {
                guard !historyOpen, !actionsBusy, model.canRead, let saver = model.saver, let connection = model.connection else {
                    throw ArtefactChatContext.ContextError.unresolved
                }
                if let openingEditor { await openingEditor.value }
                let revision: Int
                if let editor {
                    guard await editor.checkpoint(), editor.remoteVersion == nil, editor.journal.previewText == nil, !editor.showingVersions else {
                        throw ArtefactChatContext.ContextError.unresolved
                    }
                    if editor.dirty, !(await editor.save(automatic: true)) { throw ArtefactChatContext.ContextError.unresolved }
                    guard let saved = editor.localBaseVersion else { throw ArtefactChatContext.ContextError.unresolved }
                    revision = saved
                } else {
                    guard let doc = snapshot.value.doc, snapshot.value.hasBody else { throw ArtefactChatContext.ContextError.unresolved }
                    revision = doc.rowVersion
                }
                // Existing Doc versions contain full immutable envelopes keyed by row_version, not File version UUIDs.
                // Confirm the selected body is actually retrievable; mutable metadata alone is insufficient evidence.
                let versions = try await saver.versions(connection, workspace, docId: docId)
                if let historical = threadVersion {
                    guard let verified = versions.first(where: { $0.rowVersion == historical.rowVersion }),
                          try verified.chatReference(docID: docId, historical: true) == historical.chatReference(docID: docId, historical: true) else {
                        throw ArtefactChatContext.ContextError.unresolved
                    }
                    return try verified.chatReference(docID: docId, historical: true)
                }
                guard let saved = versions.first(where: { $0.rowVersion == revision }) else {
                    throw ArtefactChatContext.ContextError.unresolved
                }
                return try saved.chatReference(docID: docId, historical: false)
            }
    }

    @ViewBuilder private var platformReader: some View {
        AnyView(threadReader)
    }

    private var canEdit: Bool {
        #if os(macOS)
        guard windowScopeActive else { return false }
        #endif
        return model.isUnlocked && snapshot.value.doc?.archived == false && (snapshot.value.editable || snapshot.value.draft != nil)
    }

    var body: some View {
        #if os(iOS)
        // Observe the captured anchor before presenting the sheet; its first content must use this selection.
        let commentComposer = composer
        #endif
        platformReader
        #if os(macOS)
        .disabled(macSession?.closing == true)
        #endif
        .fixtureLabel()
        .navigationTitle("Document")
        .inlineTitle()
        .environment(\.openWiki, OpenWikiAction { [wiki] target in wiki.activate(target) })
        .wikiSheets(wiki, workspace: workspace)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 6) {
                threadRevisionControls
                if let banner = wiki.banner {
                    HStack(alignment: .top) {
                        Notice(tone: wiki.bannerIsProblem ? .warning : .info, text: banner).accessibilityIdentifier("wiki.banner")
                        Button { wiki.banner = nil } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel("Dismiss")
                    }
                }
                WikiPendingView(wiki: wiki)
            }
            .padding(.horizontal, 12).padding(.top, 6)
        }
        .onAppear { registerThreadTab() }
        #if os(iOS)
        .onChange(of: snapshot.value.doc?.title, initial: true) { _, _ in threadTab?.title = snapshot.value.doc?.title ?? "Document" }
        .onChange(of: threadVersion?.rowVersion, initial: true) { _, _ in updateThreadRevisionLabel() }
        .onChange(of: editor?.localBaseVersion) { _, _ in updateThreadRevisionLabel() }
        .onChange(of: snapshot.value.doc?.rowVersion) { _, _ in updateThreadRevisionLabel() }
        #endif
        #if os(macOS)
        .onAppear {
            macSession?.beforeClose = {
                guard !actionsBusy else { return false }
                if let openingEditor { await openingEditor.value }
                if let editor {
                    guard await editor.pauseForLifecycle(), await editor.checkpoint(), await editor.persistReview() else {
                        editor.resumeAfterLifecycle()
                        actionMessage = "The document window could not close because your latest edit could not be saved locally. Keep this window open and try again."
                        return false
                    }
                    await editor.closeAndReleaseLease(); self.editor = nil; wiki.editor = nil
                }
                return true
            }
        }
        .onChange(of: snapshot.value.doc?.title, initial: true) { _, _ in updateWindowTitle(); threadTab?.title = snapshot.value.doc?.title ?? "Document" }
        .onChange(of: model.identity) { _, _ in updateWindowTitle() }
        .onChange(of: editor != nil || openingEditor != nil, initial: true) { _, editing in
            if editing { macSession?.editingSurfaces.insert(macSurfaceId) }
            else { macSession?.editingSurfaces.remove(macSurfaceId) }
        }
        .onChange(of: windowScopeActive) { _, active in
            editor?.setWindowScopeActive(active)
            if !active { exporting = false; exportData = nil; historyOpen = false; history = [] }
            updateWindowTitle()
        }
        #endif
        .onChange(of: snapshot.value.titles) { _, titles in wiki.titles = titles }
        #if os(iOS)
        .sheet(isPresented: $showingComments) {
            NavigationStack {
                ScrollView { docComments.padding() }
                    .safeAreaInset(edge: .bottom) { commentComposer }
                    .navigationTitle("Comments")
                    .inlineTitle()
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showingComments = false } } }
            }
            .presentationDetents([.medium, .large])
        }
        #endif
        .refreshable { model.openDoc(docId, in: workspace, force: true) }
        .task { wiki.attach(model); start() }
        .onAppear {
            model.openDoc(docId, in: workspace); model.markViewed(.document, docId, in: workspace)
            // Back from a linked page: the editor opens again on the draft that was kept when this screen was left.
            wiki.isVisible = true
            Task { await wiki.refresh() }
            openFormattedPage()
        }
        .onChange(of: snapshot.value.doc?.id) { _, _ in takeEditRequest(); openFormattedPage() }
        .onChange(of: snapshot.value.hasBody) { _, _ in openFormattedPage() }
        .onChange(of: snapshot.value.editable) { _, _ in openFormattedPage() }
        .onChange(of: snapshot.value.doc?.rowVersion) { _, _ in Task { await editor?.reconcileRemote() } }
        .onChange(of: model.isUnlocked) { _, unlocked in
            if unlocked { openFormattedPage(); Task { await editor?.reconcileRemote() } }
            else { exporting = false; exportData = nil; historyOpen = false; history = [] }
        }
        .onChange(of: model.docEditRequest) { _, _ in takeEditRequest() }
        .onDisappear {
            #if os(macOS)
            macSession?.editingSurfaces.remove(macSurfaceId)
            #endif
            // Leaving for a linked page keeps the text as a draft; coming back opens the editor on that draft.
            wiki.isVisible = false
            openingGeneration = UUID()
            openingEditor?.cancel(); openingEditor = nil
            openingSlow = false; openingPreview = nil
            if let leaving = editor {
                editor = nil; wiki.editor = nil
                Task { await leaving.flush(); leaving.close() }
            }
        }
        .onChange(of: scenePhase) { _, phase in editor?.setActive(phase == .active) }
    }

    private var actionReader: some View {
        readerLayout
        #if os(macOS)
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack { Spacer(); documentActions }.padding(10).background(Amb.card)
        }
        #else
        .toolbar { ToolbarItemGroup(placement: .trailingBar) { documentActions } }
        #endif
        .fileExporter(isPresented: $exporting, document: exportData, contentType: exportType, defaultFilename: exportName) { result in
            if case .failure(let error) = result { actionMessage = "Export could not be saved: \(error.localizedDescription)" }
        }
        .sheet(isPresented: $historyOpen) {
            DocumentHistorySheet(workspace: workspace, versions: history, loading: historyLoading, error: historyError, canRestore: canEdit && !actionsBusy) { version in
                if editor == nil { beginEditing(); await openingEditor?.value }
                guard let editor else { return false }
                return await editor.restoreCanonical(version)
            }
        }
        .confirmationDialog("Delete this document?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete document", role: .destructive) { Task { await changeLifecycle(delete: true) } }
        } message: { Text("Delete ‘\(snapshot.value.doc?.title ?? "Document")’ from the shared workspace? This removes it for everyone with access. Unsaved work on this device is retained. This cannot be undone here.") }
        .confirmationDialog("Archive this document?", isPresented: $confirmArchive, titleVisibility: .visible) {
            Button("Archive document") { Task { await changeLifecycle(delete: false) } }
        } message: { Text("The document leaves active lists. Its shared content and history remain in Tower; local drafts are retained.") }
        .alert("Document actions", isPresented: Binding(get: { actionMessage != nil }, set: { if !$0 { actionMessage = nil } })) {
            Button("OK") { actionMessage = nil }
        } message: { Text(actionMessage ?? "") }
    }

    @ViewBuilder private var documentActions: some View {
        #if os(macOS)
        if let macSession {
            Button("Open in New Window", systemImage: "arrow.up.right.square") {
                Task {
                    await macSession.show()
                    updateWindowTitle()
                }
            }
            .disabled(!windowScopeActive || actionsBusy || editor != nil || openingEditor != nil || macSession.editingSurfaces.isEmpty == false)
            .help(editor != nil || openingEditor != nil ? "Save or finish editing before opening a new window." : "Open this document in its own window.")
            .accessibilityIdentifier("doc.window.open")
            if editor != nil || openingEditor != nil || macSession.editingSurfaces.isEmpty == false {
                Text("Save or finish editing to open a new window.").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                    .accessibilityIdentifier("doc.window.finishEditing")
            }
        }
        #endif
        Menu {
            Button("Export as .md") { Task { await exportDocument(pdf: false) } }
                .disabled(!model.isUnlocked || !snapshot.value.hasBody || actionsBusy).accessibilityIdentifier("doc.export.md")
            Button("Export as .pdf") { Task { await exportDocument(pdf: true) } }
                .disabled(!model.isUnlocked || !snapshot.value.hasBody || actionsBusy).accessibilityIdentifier("doc.export.pdf")
            Button("Copy reference") {
                if let doc = snapshot.value.doc { Pasteboard.copy(DocumentActionText.reference(title: doc.title, docId: doc.id)); actionMessage = "Reference copied." }
            }.disabled(snapshot.value.doc == nil || !model.isUnlocked).accessibilityIdentifier("doc.reference")
            Button("Versioning") { Task { await openHistory() } }
                .disabled(!model.isUnlocked || actionsBusy).accessibilityIdentifier("doc.versioning")
            Divider()
            Button("Move…") { Task { await wiki.refresh(); wiki.sheet = .move } }
                .disabled(snapshot.value.doc == nil || !model.isUnlocked || actionsBusy)
                .accessibilityIdentifier("doc.move")
            Button("Archive document") { lifecycleTarget = snapshot.value.doc; confirmArchive = true }
                .disabled(!canManage).accessibilityIdentifier("doc.archive")
            Button("Delete document", role: .destructive) { lifecycleTarget = snapshot.value.doc; confirmDelete = true }
                .disabled(!canManage).accessibilityIdentifier("doc.delete")
        } label: { Label("Document actions", systemImage: "ellipsis.circle") }
            .accessibilityLabel("Document actions").accessibilityIdentifier("doc.actions")
        if editor == nil {
            Button(snapshot.value.draft == nil ? "Edit" : "Continue editing") { beginEditing() }
                .disabled(!canEdit || actionsBusy)
                .accessibilityIdentifier("doc.edit")
        }
    }

    #if os(macOS)
    private func updateWindowTitle() {
        guard let macSession else { return }
        let sameIdentity = model.isUnlocked && model.identity.npub == macSession.key.signer
        macSession.window?.title = sameIdentity ? "\(snapshot.value.doc?.title ?? "Document") — \(workspace.label)" : "Document — Locked"
    }
    #endif

    private var canManage: Bool {
        model.isUnlocked && snapshot.value.doc?.archived == false && editor?.permissionDenied != true && !actionsBusy
    }

    private func openHistory() async {
        guard let saver = model.saver, let connection = model.connection else { return }
        history = []; historyError = nil; historyLoading = true; historyOpen = true
        defer { historyLoading = false }
        do {
            let loaded = try await saver.versions(connection, workspace, docId: docId)
            guard wiki.isVisible, model.isUnlocked, model.connection?.id == connection.id, model.selectedWorkspaceId == workspace.id else { historyOpen = false; return }
            history = loaded
        }
        catch { historyError = "Shared version history could not load: \(error.localizedDescription). Local drafts and recoveries are unchanged." }
    }

    private func exportDocument(pdf: Bool) async {
        guard model.isUnlocked else { return }
        let connectionId = model.connection?.id
        actionsBusy = true
        defer { actionsBusy = false }
        if let editor, !(await editor.checkpoint()) { actionMessage = "Could not capture current edits. Export cancelled; your draft is retained."; return }
        let key = DocDraft.key(connectionId: model.connection?.id ?? "", workspaceId: workspace.id, docId: docId)
        do {
            let draft = editor == nil ? nil : try await store.reader.docDraft(key: key)
            let cached = try await store.reader.docBody(workspaceId: workspace.id, docId: docId)
            guard let bytes = draft?.body ?? cached?.bytes else { actionMessage = "Download the document before exporting."; return }
            let title = draft?.title ?? snapshot.value.doc?.title ?? "Document"
            let body = DocumentBody(bytes: bytes, contentType: draft?.contentType ?? cached?.contentType ?? "")
            guard body.isEditable else { actionMessage = "This document format cannot be exported without losing content. Open it on the web to export."; return }
            let data: Data
            if pdf {
                data = try await DocumentExport.pdf(title: title, body: body) { id in
                    guard wiki.isVisible, model.isUnlocked, model.selectedWorkspaceId == workspace.id, model.connection?.id == connectionId, !Task.isCancelled else { return nil }
                    if let file = model.fileCache?.attachment(workspaceId: workspace.id, objectId: id) { return DocumentEditorImages.dataURL(file) }
                    model.downloadAttachment(id, in: workspace)
                    for _ in 0..<100 {
                        guard wiki.isVisible, model.isUnlocked, model.selectedWorkspaceId == workspace.id, model.connection?.id == connectionId, !Task.isCancelled else { return nil }
                        try? await Task.sleep(for: .milliseconds(200))
                        if let file = model.fileCache?.attachment(workspaceId: workspace.id, objectId: id) { return DocumentEditorImages.dataURL(file) }
                    }
                    return nil
                }
            } else { data = DocumentExport.markdown(title: title, body: body) }
            guard wiki.isVisible, model.isUnlocked, model.connection?.id == connectionId, model.selectedWorkspaceId == workspace.id, !Task.isCancelled else { return }
            exportData = BrowserDownloadFile(bytes: data)
            exportType = pdf ? .pdf : (UTType(filenameExtension: "md") ?? .plainText)
            let safe = title.replacingOccurrences(of: "[^a-zA-Z0-9_\\- ]", with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
            exportName = (safe.isEmpty ? "document" : String(safe.prefix(100))) + (pdf ? ".pdf" : ".md")
            exporting = true
        } catch { actionMessage = "Export failed: \(error.localizedDescription)" }
    }

    private func changeLifecycle(delete: Bool) async {
        guard canManage, let doc = lifecycleTarget, let saver = model.saver, let connection = model.connection else { return }
        actionsBusy = true
        defer { actionsBusy = false }
        if let editor {
            guard await editor.pauseForLifecycle() else { actionMessage = "Your draft could not be preserved or a save is in progress; the document was not changed."; return }
        }
        do {
            try await saver.setLifecycle(connection, workspace, doc: doc, delete: delete)
            editor?.close(); editor = nil; wiki.editor = nil; automaticEditing = false
            dismiss()
        } catch {
            editor?.resumeAfterLifecycle()
            model.openDoc(docId, in: workspace, force: true)
            actionMessage = "The operation was not confirmed: \(error.localizedDescription). Your draft is retained. Refresh and check the document before trying again; no automatic retry was queued."
        }
    }

    private func openFormattedPage() {
        takeEditRequest()
        let wantsEdit = model.documentOpeningMode == .edit
        if automaticEditing && wantsEdit && canEdit { beginEditing() }
    }

    /// A canvas document's Edit opens this screen with Edit already on.
    private func takeEditRequest() {
        guard model.docEditRequest == docId, snapshot.value.doc != nil, canEdit else { return }
        model.docEditRequest = nil
        if canEdit && editor == nil { beginEditing() }
    }

    private func beginEditing() {
        #if os(macOS)
        guard windowScopeActive else { return }
        #endif
        guard canEdit, editor == nil, openingEditor == nil, let doc = snapshot.value.doc, let connection = model.connection else { return }
        let created = DocEditorModel(doc: doc, workspace: workspace, store: store, connection: connection, app: model)
        created.wiki = wiki
        let generation = UUID()
        openingGeneration = generation
        openingEditor = Task {
            defer { if openingGeneration == generation { openingEditor = nil; openingSlow = false; openingPreview = nil } }
            await created.load()
            // A held inspection or lease must not hide the local draft or trap the user: after a moment the reader
            // shows the draft as read-only text with Copy, and Cancel stops the opening.
            let slow = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, openingGeneration == generation, editor == nil else { return }
                openingSlow = true
                guard let draft = snapshot.value.draft else { return }
                let text = await Task.detached(priority: .userInitiated) { DocumentBody(bytes: draft.body, contentType: draft.contentType).markdown }.value
                guard !Task.isCancelled, openingGeneration == generation, editor == nil, model.isUnlocked else { return }
                openingPreview = text
            }
            // Resolve known permission denial before displaying an editable surface.
            // Transport failures still permit the existing durable offline draft flow.
            let allowed = await created.prepareOpening()
            slow.cancel()
            // A cancelled or superseded opening closes its model, which releases any lease that arrives late.
            guard !Task.isCancelled, openingGeneration == generation, allowed, model.isUnlocked else { created.close(); return }
            #if os(macOS)
            guard windowScopeActive else { created.close(); return }
            #endif
            wiki.editor = created
            wiki.beforeLeaving = { [weak created] in await created?.checkpoint() ?? true }
            editor = created
            if threadTab?.attached == false { created.detachFromThread() }
            #if DEBUG
            threadTab?.testingDocument = created
            #endif
            created.holdLease()
        }

    }

    /// Stops checking edit access. The check's late answer is discarded and a late lease is released.
    private func cancelOpening() {
        openingGeneration = UUID()
        openingEditor?.cancel(); openingEditor = nil
        openingSlow = false; openingPreview = nil
        automaticEditing = false
    }

    @ViewBuilder private var openingStatus: some View {
        if openingSlow, openingEditor != nil, editor == nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking edit access… You can keep reading or leave this page.").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                Spacer(minLength: 0)
                Button("Cancel") { cancelOpening() }.accessibilityIdentifier("doc.opening.cancel")
            }
            .accessibilityElement(children: .contain).accessibilityIdentifier("doc.opening.status")
            if let openingPreview {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Unsaved draft on this \(Device.name) — read-only until edit access is confirmed").font(.amb(.footnote).weight(.semibold))
                        Spacer(minLength: 0)
                        Button("Copy") { Pasteboard.copy(openingPreview); actionMessage = "Draft text copied." }
                            .accessibilityIdentifier("doc.opening.preview.copy")
                    }
                    ScrollView { Text(openingPreview).font(.amb(.body)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: 320)
                        .accessibilityIdentifier("doc.opening.preview.text")
                }
                .padding(12)
                .background(Amb.muted, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityElement(children: .contain).accessibilityIdentifier("doc.opening.preview")
            }
        }
    }

    @ViewBuilder private var readerLayout: some View {
        #if os(macOS)
        GeometryReader { geometry in
            let commentsWidth = min(340, max(250, geometry.size.width * 0.3))
            // A narrow page column (small window) gets smaller margins and a two-row edit bar.
            let compact = geometry.size.width - (commentsExpanded ? commentsWidth : 44) < 720
            HStack(alignment: .top, spacing: 0) {
                Group {
                    if let editor {
                        DocumentEditingPage(editor: editor, compact: compact, onFinish: { automaticEditing = false; self.editor = nil })
                    } else {
                        ScrollViewReader { scroll in
                            ScrollView { paper(compact: compact).padding(.horizontal, compact ? 14 : 28).padding(.vertical, 24).frame(maxWidth: .infinity) }
                                .onChange(of: revealRevision) { _, _ in
                                    if let value = revealed, let result = DocumentAnchors.resolve(value, in: snapshot.value.spans) {
                                        withAnimation { scroll.scrollTo(result.span.path.first ?? 0, anchor: .center) }
                                    }
                                }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Amb.paperSurround)
                // The surround is always light, so the page column (edit bar included) is drawn in light appearance.
                .environment(\.colorScheme, .light)
                Divider()
                VStack(spacing: 0) {
                    HStack {
                        if commentsExpanded { Spacer() }
                        Button { commentsExpanded.toggle() } label: {
                            Image(systemName: commentsExpanded ? "sidebar.right" : "text.bubble")
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(commentsExpanded ? "Collapse comments panel" : "Expand comments panel")
                        .help(commentsExpanded ? "Collapse comments panel" : "Expand comments panel")
                        .accessibilityIdentifier("doc.commentsPanel.toggle")
                    }
                    if commentsExpanded {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                if let editor {
                                    DocumentEditorStatus(editor: editor)
                                        .accessibilityElement(children: .contain)
                                        .accessibilityIdentifier("doc.statusPanel")
                                    Divider()
                                }
                                docComments
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                        }
                        Divider()
                        composer
                    } else if let editor {
                        Button { commentsExpanded = true } label: {
                            Image(systemName: editor.statusTone == .error || editor.statusTone == .warning ? "exclamationmark.circle.fill" : editor.saving ? "arrow.trianglehead.2.clockwise" : editor.dirty ? "circle.dotted" : "checkmark.circle")
                                .foregroundStyle(editor.statusTone == .error || editor.statusTone == .warning ? Color.orange : Amb.mutedForeground)
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Document status: \(editor.status ?? editor.leaseState). \(editor.dirty ? "Changes pending sync." : "") Expand comments panel")
                        .help([editor.leaseState, editor.status, editor.dirty ? "Changes pending sync" : nil].compactMap { $0 }.joined(separator: " · "))
                        .accessibilityIdentifier("doc.statusPanel.expand")
                    }
                    if !commentsExpanded { Spacer(minLength: 0) }
                }
                .frame(width: commentsExpanded ? commentsWidth : 44)
                .background(Amb.card)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("doc.commentColumn")
            }
        }
        .background(Amb.background)
        .onChange(of: editor?.commentRequest) { _, selected in beginSelectionComment(selected) }
        #else
        VStack(spacing: 0) {
            if let editor {
                HStack {
                    DocumentCancelButton(editor: editor) { automaticEditing = false; self.editor = nil }
                    Spacer()
                    Button { showingComments = true } label: { Label("Comments", systemImage: "text.bubble") }
                        .accessibilityIdentifier("doc.comments")
                    Spacer()
                    Button("Save") { Task { _ = await editor.save() } }
                        .disabled(editor.saving || !model.isUnlocked || !editor.pageReady)
                        .accessibilityIdentifier("editor.save")
                }.padding(.horizontal, 12).padding(.vertical, 6)
                DocumentFormatBar(editor: editor, compact: true).padding(.horizontal, 12)
                DocumentEditSurface(editor: editor)
                    .modifier(DocumentPaper(fill: true, compact: true))
                    .padding(.horizontal, 10).padding(.bottom, 8)
            } else {
                ScrollView { paper(compact: true).padding(12).tabletReadingWidth() }
                Button("Comments") { showingComments = true }.padding(8).accessibilityIdentifier("doc.comments")
            }
        }
        .background(Amb.paperSurround)
        .environment(\.colorScheme, .light)
        .onChange(of: editor?.commentRequest) { _, selected in beginSelectionComment(selected) }
        #endif
    }

    private func beginSelectionComment(_ selected: DocumentAnchor?) {
        guard let selected, let editor, !editor.saving, model.isUnlocked else { return }
        editor.commentRequest = nil
        Task {
            if let saved = await editor.commentAnchor(selected) {
                commentsExpanded = true; commentFilter = "open"
                anchor = saved; replyTo = nil; revealed = saved
                #if os(iOS)
                showingComments = true
                #endif
            }
        }
    }

    private func paper(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let doc = snapshot.value.doc {
                Text(doc.title).font(Amb.documentTitle).foregroundStyle(Amb.paperInk).accessibilityIdentifier("doc.title")
                Text([snapshot.value.choice.scopeName(doc.scopeId), snapshot.value.choice.channelName(doc.channelId).map { "#\($0)" }, ChatTime.label(doc.updatedAt)]
                    .compactMap { $0 }.joined(separator: " · ")).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
            }
            openingStatus
            if let draft = snapshot.value.draft, openingPreview == nil {
                Button { beginEditing() } label: {
                    Notice(tone: draft.state == .recovery || draft.state == .conflict ? .warning : .info,
                           text: draft.lastError ?? "You have unsaved edits on this \(Device.name). Continue editing to save or discard them.")
                }
                .buttonStyle(.plain).accessibilityIdentifier("doc.draftBanner")
            }
            if let reason = snapshot.value.readOnlyReason { Notice(tone: .info, text: reason) }
            if snapshot.value.hasBody {
                documentBlocks
                if snapshot.value.doc != nil {
                    WikiBacklinksView(docId: docId, workspace: workspace, store: store, context: wiki.context)
                        .padding(.top, 8)
                }
            } else if snapshot.loaded {
                SyncNote(text: model.syncError(forKey: WorkspaceSync.docKey(workspace.id, docId))
                         ?? (model.isUnlocked ? "Loading document…" : "This document is not saved on this \(Device.name) yet. Unlock to load it."))
            }
        }
        .modifier(DocumentPaper(compact: compact))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("doc.paper")
    }

    private var documentBlocks: some View {
        RichBlocksView(blocks: snapshot.value.blocks, style: .document, workspace: workspace)
            .accessibilityElement(children: .contain).accessibilityIdentifier("doc.body")
            .environment(\.documentSelection, DocumentSelectionContext(spans: snapshot.value.spans, version: snapshot.value.doc?.rowVersion, selected: revealed, begin: { selected in
                commentsExpanded = true; commentFilter = "open"
                anchor = selected; revealed = selected; revealRevision += 1; replyTo = nil
                #if os(iOS)
                showingComments = true
                #endif
            }))
    }

    private var docComments: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Comments").font(.amb(.headline)).foregroundStyle(Amb.itemHeading)
            Picker("Comment threads", selection: $commentFilter) {
                Text("Active").tag("open")
                Text("Resolved").tag("resolved")
            }.pickerStyle(.segmented).accessibilityIdentifier("doc.comments.filter")
            ForEach(snapshot.value.comments.filter { $0.parentCommentId == nil && ($0.status == "resolved" ? "resolved" : "open") == commentFilter }) { c in
                VStack(alignment: .leading, spacing: 8) {
                    if let quote = c.anchorQuote, !quote.isEmpty {
                        Button {
                            if let found = c.documentAnchor {
                                revealed = found; revealRevision += 1
                                editor?.page?.reveal(found)
                                #if os(iOS)
                                showingComments = false
                                #endif
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("“\(quote)”").lineLimit(4)
                                if c.documentAnchor.flatMap({ DocumentAnchors.resolve($0, in: snapshot.value.spans) }) == nil {
                                    Text("Original selection unavailable").font(.amb(.caption))
                                } else { Label("Locate text", systemImage: "text.magnifyingglass").font(.amb(.caption)) }
                            }
                        }.buttonStyle(.plain).foregroundStyle(Amb.primaryText)
                    }
                CommentRow(comment: c, people: snapshot.value.people, workspace: workspace)
                    .contextMenu {
                        let resolved = c.status == "resolved"
                        Button(resolved ? "Reopen" : "Resolve") {
                            model.submit(WriteIntent(kind: .docCommentStatus, targetId: c.id,
                                                     payload: ["doc_id": docId, "status": resolved ? "open" : "resolved", "row_version": c.rowVersion, "expected_status_row_version": c.statusRowVersion ?? 0]), in: workspace)
                        }
                    }
                    ForEach(snapshot.value.comments.filter { $0.parentCommentId == c.id }) { reply in
                        CommentRow(comment: reply, people: snapshot.value.people, workspace: workspace).padding(.leading, 14)
                    }
                    HStack {
                        if c.status != "resolved" {
                            Button("Reply") { replyTo = c; anchor = c.documentAnchor }.font(.amb(.caption))
                                .accessibilityIdentifier("doccomment.reply.\(c.id)")
                        }
                        Spacer()
                        Button(c.status == "resolved" ? "Reopen" : "Resolve") {
                            model.submit(WriteIntent(kind: .docCommentStatus, targetId: c.id,
                                payload: ["doc_id": docId, "status": c.status == "resolved" ? "open" : "resolved", "row_version": c.rowVersion, "expected_status_row_version": c.statusRowVersion ?? 0]), in: workspace)
                        }.font(.amb(.caption)).accessibilityIdentifier("doccomment.status.\(c.id)")
                    }
                }
                .padding(10).background(Amb.muted, in: RoundedRectangle(cornerRadius: 8))
            }
            ForEach(snapshot.value.pendingComments) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.string("body") ?? "").foregroundStyle(Amb.mutedForeground)
                    WriteStatusLine(item: item, label: "Comment")
                }
            }
            if !snapshot.value.comments.contains(where: { $0.parentCommentId == nil && ($0.status == "resolved" ? "resolved" : "open") == commentFilter }) && snapshot.value.pendingComments.isEmpty {
                Text(commentFilter == "resolved" ? "No resolved comments." : "No active comments.").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
            }
        }
        .onChange(of: snapshot.value.comments.filter { $0.parentCommentId == nil && $0.status == "resolved" }.map(\.id)) { _, ids in
            if let replyTo, ids.contains(replyTo.id) { self.replyTo = nil; anchor = nil }
            if snapshot.value.comments.contains(where: { ids.contains($0.id) && $0.documentAnchor == revealed }) { revealed = nil }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if anchor != nil || replyTo != nil {
                HStack(alignment: .top) {
                    Text(replyTo.map { "Replying to \(displayName($0.senderNpub, snapshot.value.names, me: model.identity.npub))" } ?? "Selected text")
                    Spacer()
                    Button { anchor = nil; replyTo = nil; revealed = nil } label: { Image(systemName: "xmark.circle") }
                }.font(.amb(.caption))
                if let anchor { Text("“\(anchor.quote)”").font(.amb(.footnote)).lineLimit(4).foregroundStyle(Amb.primaryText) }
            }
            HStack(alignment: .bottom, spacing: 8) {
            ContentTextEntry(text: $comment, placeholder: replyTo == nil ? "Comment on this document" : "Reply", workspace: workspace, field: "doc-comment-\(docId)-\(replyTo?.id ?? "root")", actorMentions: true)
                .lineLimit(1...5)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Amb.muted, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .accessibilityIdentifier("doccomment.field")
            Button {
                let text = comment.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                var payload: [String: any Sendable] = ["body": text, "mentions": CommentMentions.actors(in: text).map(\.requestObject)]
                if let anchor { payload["metadata"] = anchor.metadata }
                if let replyTo { payload["parent_comment_id"] = replyTo.id }
                if model.submit(WriteIntent(kind: .docComment, targetId: docId, payload: payload), in: workspace) { comment = ""; anchor = nil; replyTo = nil; commentFilter = "open" }
            } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 30)) }
                .disabled(!model.isUnlocked || comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Send comment").accessibilityIdentifier("doccomment.send")
        }
            }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Amb.card)
    }

    private func start() {
        let w = workspace.id, id = docId, store = store, connection = model.connection?.id ?? ""
        snapshot.start(store: store, matches: { ($0.workspaceId == w && [.docs, .docBodies, .docDrafts, .comments, .writes, .members, .agents, .channels, .scopes].contains($0.table)) || $0.table == .profiles }) {
            async let doc = store.reader.doc(workspaceId: w, id: id)
            async let cached = store.reader.docBody(workspaceId: w, docId: id)
            async let draft = store.reader.docDraft(key: DocDraft.key(connectionId: connection, workspaceId: w, docId: id))
            async let comments = store.reader.comments(workspaceId: w, parent: .doc, parentId: id)
            async let writes = store.reader.writes(connectionId: connection, workspaceId: w, targetId: id)
            async let people = store.reader.people(connectionId: connection, workspaceId: w)
            async let choice = scopeChoice(store, w)
            async let everyDoc = store.reader.docs(workspaceId: w, limit: 2000)
            let pages = try await everyDoc
            var snapshot = DocumentSnapshot(doc: try await doc, draft: try await draft, comments: try await comments,
                                            pendingComments: try await writes.filter { $0.kind == .docComment },
                                            people: try await people, names: try await people.names, choice: try await choice)
            snapshot.titles = Dictionary(pages.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
            // Decoding and layout preparation happen here, off the main actor.
            if let body = try await cached {
                let decoded = DocumentBody(bytes: body.bytes, contentType: body.contentType)
                snapshot.hasBody = true
                snapshot.blocks = WikiLinks.retitled(DocumentRender.blocks(decoded), docs: pages)
                snapshot.spans = decoded.editorState.map(DocumentAnchors.spans) ?? DocumentAnchors.markdownSpans(decoded.markdown, blocks: snapshot.blocks)
                snapshot.editable = decoded.isEditable
                if case .readOnly(let reason) = decoded.editing { snapshot.readOnlyReason = reason + " Open it on the web to edit." }
            }
            return snapshot
        }
    }
}

/// The white page: generous margins, dark ink in both appearances, centred on the lavender surround.
struct DocumentPaper: ViewModifier {
    var fill = false
    var compact = false
    func body(content: Content) -> some View {
        content
            #if os(macOS)
            .padding(.horizontal, compact ? 24 : 56).padding(.vertical, compact ? 24 : 44)
            #else
            .padding(.horizontal, compact ? 14 : 22).padding(.vertical, compact ? 12 : 24)
            #endif
            .frame(maxWidth: .infinity, maxHeight: fill ? .infinity : nil, alignment: .topLeading)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(PlatformColor(hex: 0xE4DFF0)), lineWidth: 1))
            .shadow(color: Color(PlatformColor(hex: 0x2B1B3C)).opacity(0.06), radius: 10, y: 2)
            .environment(\.colorScheme, .light)
            .frame(maxWidth: 860)
    }
}

// MARK: Editor

/// Mac: the document page turned into the editor, in place (formatting bar above the page, Save and Cancel beside it).
struct DocumentEditingPage: View {
    let editor: DocEditorModel
    var compact = false
    let onFinish: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            DocumentEditBar(editor: editor, compact: compact, onFinish: onFinish)
                .padding(.horizontal, compact ? 12 : 20).padding(.vertical, 8)
            DocumentEditSurface(editor: editor)
                .modifier(DocumentPaper(fill: true, compact: compact))
                .padding(.horizontal, compact ? 14 : 28).padding(.bottom, compact ? 12 : 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// iPhone and iPad: the same editor full screen, on the same page and surround.
struct DocumentEditorScreen: View {
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    let editor: DocEditorModel
    let onFinish: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                DocumentFormatBar(editor: editor, compact: isCompact)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                DocumentEditSurface(editor: editor)
                    .modifier(DocumentPaper(fill: true))
                    .padding(.horizontal, 10).padding(.bottom, 8)
                    .tabletReadingWidth()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Amb.paperSurround)
            .environment(\.colorScheme, .light)
            .navigationTitle("Edit")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { DocumentCancelButton(editor: editor, onFinish: onFinish) }
                ToolbarItem(placement: .confirmationAction) { DocumentSaveButton(editor: editor, onFinish: onFinish) }
            }
        }
        .onChange(of: scenePhase) { _, phase in editor.setActive(phase == .active) }
    }

    private var isCompact: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }
}

/// Formatting on the left; save status, Cancel and Save on the right.
struct DocumentEditBar: View {
    let editor: DocEditorModel
    var compact = false
    let onFinish: () -> Void

    var body: some View {
        if compact {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) { Spacer(); actions }
                DocumentFormatBar(editor: editor, compact: true)
            }
            .controlSize(.regular)
        } else {
            HStack(spacing: 12) {
                DocumentFormatBar(editor: editor)
                Spacer(minLength: 8)
                actions
            }
            .controlSize(.regular)
        }
    }

    @ViewBuilder private var actions: some View {
        DocumentCancelButton(editor: editor, onFinish: onFinish).buttonStyle(.bordered)
        DocumentSaveButton(editor: editor, onFinish: onFinish).buttonStyle(.borderedProminent)
    }
}

struct DocumentSaveButton: View {
    @Environment(AppModel.self) private var model
    let editor: DocEditorModel
    let onFinish: () -> Void

    var body: some View {
        Button("Save") {
            Task { if await editor.save() { editor.close(); onFinish() } }
        }
        .keyboardShortcut("s", modifiers: .command)
        .disabled(editor.saving || !model.isUnlocked || !editor.pageReady)
        .font(.amb(.body).weight(.semibold))
        .accessibilityIdentifier("editor.save")
    }
}

/// Cancel: without changes it just closes; with changes it asks whether to keep the draft on this device or discard it.
struct DocumentCancelButton: View {
    let editor: DocEditorModel
    let onFinish: () -> Void
    @State private var asking = false

    var body: some View {
        Button("Cancel") {
            if editor.dirty { asking = true }
            else { Task { if await editor.persistReview() { editor.close(); onFinish() } } }
        }
        .keyboardShortcut(.cancelAction)
        .font(.amb(.body))
        .accessibilityIdentifier("editor.close")
        .confirmationDialog("You have unsaved edits", isPresented: $asking, titleVisibility: .visible) {
            Button("Keep draft on this \(Device.name)") {
                Task { if await editor.checkpoint(), await editor.persistReview() { editor.close(); onFinish() } }
            }
            .accessibilityIdentifier("editor.keepDraft")
            Button("Discard edits", role: .destructive) {
                Task { if await editor.persistReview() { await editor.discardDraft(); editor.close(); onFinish() } }
            }
            .accessibilityIdentifier("editor.discard")
        } message: {
            Text("A kept draft stays on this \(Device.name) and is not sent until you save it.")
        }
    }
}

/// The formatting toolbar: block style, inline marks, link, lists, quote, code, rule, undo and redo. It acts on the
/// page's selection and shows what is active there.
struct DocumentFormatBar: View {
    let editor: DocEditorModel
    /// Narrow: the less used tools move into a More menu.
    var compact = false
    @State private var linking = false
    @State private var href = ""

    var body: some View {
        let f = editor.formatting
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                Menu {
                    Button("Text") { editor.command("paragraph") }
                    Button("Heading 1") { editor.command("heading", ["level": "1"]) }
                    Button("Heading 2") { editor.command("heading", ["level": "2"]) }
                    Button("Heading 3") { editor.command("heading", ["level": "3"]) }
                } label: {
                    // A fixed width, so the tools after it never move under the pointer when the style changes.
                    Text(f.heading > 0 ? "Heading \(f.heading)" : "Text").font(.amb(.callout).weight(.medium)).lineLimit(1)
                        .frame(width: 84 * TextScaleFactor.current, alignment: .leading)
                }
                .menuStyle(.button).fixedSize()
                .accessibilityLabel("Text style").accessibilityIdentifier("editor.format.style")
                divider
                tool("bold", "Bold", f.bold, "bold")
                tool("italic", "Italic", f.italic, "italic")
                if !compact {
                    tool("strikethrough", "Strikethrough", f.strike, "strike")
                    tool("chevron.left.forwardslash.chevron.right", "Inline code", f.code, "code")
                }
                Button { href = f.link ?? ""; linking = true } label: { icon("link", active: f.link != nil) }
                    .help("Link").accessibilityLabel("Link").accessibilityIdentifier("editor.format.link")
                Button { editor.wiki?.openToolbarPicker() } label: { icon("link.badge.plus", active: false) }
                    .help("Link to doc or note").accessibilityLabel("Link to doc or note").accessibilityIdentifier("editor.format.wikilink")
                divider
                tool("list.bullet", "Bulleted list", f.bulletList, "bulletList")
                tool("list.number", "Numbered list", f.orderedList, "orderedList")
                tool("checklist", "Task list", f.taskList, "taskList")
                if compact {
                    Menu {
                        Button("Strikethrough") { editor.command("strike") }
                        Button("Inline code") { editor.command("code") }
                        Button("Quote") { editor.command("blockquote") }
                        Button("Code block") { editor.command("codeBlock") }
                        Button("Divider") { editor.command("horizontalRule") }
                        Divider()
                        Button("Undo") { editor.command("undo") }.disabled(!f.canUndo)
                        Button("Redo") { editor.command("redo") }.disabled(!f.canRedo)
                    } label: { icon("ellipsis", active: f.strike || f.code || f.blockquote || f.codeBlock) }
                        .menuStyle(.button).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("More formatting").accessibilityIdentifier("editor.format.more")
                } else {
                    tool("text.quote", "Quote", f.blockquote, "blockquote")
                    tool("curlybraces", "Code block", f.codeBlock, "codeBlock")
                    tool("minus", "Divider", false, "horizontalRule")
                    divider
                    tool("arrow.uturn.backward", "Undo", false, "undo").disabled(!f.canUndo)
                    tool("arrow.uturn.forward", "Redo", false, "redo").disabled(!f.canRedo)
                }
            }
            .buttonStyle(.borderless)
            .disabled(!editor.pageReady)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editor.toolbar")
        .alert("Link", isPresented: $linking) {
            TextField("https://", text: $href).accessibilityIdentifier("editor.link.field")
            Button("Apply") { applyLink() }
            if editor.formatting.link != nil { Button("Remove link", role: .destructive) { editor.command("link", ["href": ""]) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Links open outside the editor.")
        }
    }

    private var divider: some View { Divider().frame(height: 18).padding(.horizontal, 4) }

    private func icon(_ symbol: String, active: Bool) -> some View {
        Image(systemName: symbol)
            .font(.amb(.body).weight(active ? .bold : .regular))
            .frame(width: 30, height: 28)
            .foregroundStyle(active ? Amb.primaryForeground : Amb.foreground)
            .background(active ? Amb.primaryButton : Color.clear, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
            .contentShape(Rectangle())
    }

    private func tool(_ symbol: String, _ label: String, _ active: Bool, _ command: String) -> some View {
        Button { editor.command(command) } label: { icon(symbol, active: active) }
            .help(label)
            .accessibilityLabel(label)
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier("editor.format.\(command)")
    }

    /// Only web and mail links (the web Link extension's own rule); anything else is not applied.
    private func applyLink() {
        var value = href.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { editor.command("link", ["href": ""]); return }
        if !value.contains(":") { value = "https://" + value }
        guard let url = URL(string: value), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return }
        editor.command("link", ["href": value])
    }
}

/// Same status and recovery controls, placed in the Mac comments panel or compact iOS page.
struct DocumentEditorStatus: View {
    @Bindable var editor: DocEditorModel
    @State private var confirmDiscard = false
    @State private var confirmTakeover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Circle().fill(editor.leaseState.contains("lease held") ? Color.green : Amb.mutedForeground).frame(width: 7, height: 7)
                Text(editor.leaseState).accessibilityIdentifier("editor.lease")
                #if os(iOS)
                if editor.dirty { Text("· Changes pending sync").accessibilityIdentifier("editor.dirty") }
                #endif
                if !editor.recoveries.isEmpty {
                    Button { Task { await editor.openVersions() } } label: { Image(systemName: "clock.arrow.circlepath") }
                        .accessibilityLabel("Saved versions — previous edits available").help("Saved versions")
                        .accessibilityIdentifier("editor.versions")
                }
            }
            .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
            #if os(macOS)
            if editor.dirty { Text("Changes pending sync").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).accessibilityIdentifier("editor.dirty") }
            #endif
            if let synced = editor.lastSyncedAt { Text("Last synced \(synced.formatted(date: .omitted, time: .shortened))").font(.amb(.caption)) }
            if editor.hasReviewWork {
                Button(editor.remoteVersion == nil ? "Review changes / Preserved drafts" : "Newer version available — Review changes") {
                    Task { await editor.openReview() }
                }
                .accessibilityIdentifier("editor.reviewChanges")
                .disabled(editor.saving || editor.takingOver)
            }
            if editor.concurrentEditing && editor.needsEditingResume {
                Button("Resume editing") { Task { await editor.takeOverForMerge() } }
                    .disabled(editor.saving || editor.takingOver)
            }
            if editor.canTakeover && !editor.concurrentEditing {
                Button("Take over editing…") { confirmTakeover = true }
                    .disabled(editor.saving || editor.takingOver).accessibilityIdentifier("editor.takeover")
                    .confirmationDialog("Take over from the current editor?", isPresented: $confirmTakeover, titleVisibility: .visible) {
                        Button("Preserve my draft and load latest cloud version") { Task { await editor.takeover() } }
                    } message: { Text("This device will load the latest cloud version and stop the previous editor from saving over it. Any divergent local edits are kept as recovery history.") }
            }
            if let status = editor.status {
                Notice(tone: editor.statusTone, text: status).accessibilityIdentifier("editor.status")
                if editor.dirty, editor.statusTone == .warning || editor.statusTone == .error {
                    HStack(spacing: 16) {
                        Button("Copy my text") { Pasteboard.copy(editor.draftText) }
                        Button("Discard my edits", role: .destructive) { confirmDiscard = true }.accessibilityIdentifier("editor.discardEdits")
                    }
                    .font(.amb(.footnote).weight(.semibold))
                    .buttonStyle(.borderless)
                }
            }
        }
        .confirmationDialog("Discard your unsaved edits?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard edits", role: .destructive) { Task { await editor.discardDraft() } }
        }
    }
}

/// Title, lease and save status, pasted uploads, and the editor page, on the white page.
struct DocumentEditSurface: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var editor: DocEditorModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Title", text: $editor.title, axis: .vertical)
                .textFieldStyle(.plain)
                .font(Amb.documentTitle)
                .foregroundStyle(Amb.paperInk)
                .accessibilityIdentifier("editor.title").disabled(editor.takingOver || editor.followingRemote || editor.permissionDenied || !model.isUnlocked)
            #if os(iOS)
            DocumentEditorStatus(editor: editor)
            #endif
            if let uploads = model.uploads {
                ComposerPastedUploads(uploads: uploads, target: editor.uploadTarget, text: editor.uploadText)
            }
            switch editor.mode {
            case .loading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .rich, .markdown:
                if BoardEditorBundle.available {
                    DocumentEditorWebView(editor: editor)
                        .allowsHitTesting(!editor.takingOver)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityLabel("Document text")
                } else {
                    Notice(tone: .error, text: "The document editor is missing from this build.")
                }
            case .unavailable(let reason):
                Notice(tone: .info, text: reason)
            }
        }
        .overlay(alignment: .top) {
            if let query = editor.wikiQuery, let wiki = editor.wiki {
                WikiQueryPanel(wiki: wiki, query: query).padding(.top, 96)
            }
        }
        .sheet(isPresented: $editor.showingVersions) { DocumentVersionChoice(editor: editor) }
        .sheet(isPresented: $editor.showingReview, onDismiss: { Task { await editor.persistReview() } }) { DocumentRemoteReview(editor: editor) }
        .onChange(of: model.syncStatus) { _, _ in editor.deliverImages() }
        .onChange(of: model.connectionStatus) { _, state in
            if state == .connected { Task { await editor.reconcileRemote() } }
        }
        .onChange(of: TextScale.shared.factor, initial: true) { _, _ in editor.page?.setStyle(DocumentEditorStyle.sizes()) }
        .onChange(of: dynamicTypeSize) { _, _ in editor.page?.setStyle(DocumentEditorStyle.sizes()) }
        .onChange(of: model.isUnlocked) { _, unlocked in editor.page?.setEditable(unlocked && !editor.followingRemote && !editor.permissionDenied) }
        .onChange(of: editor.followingRemote) { _, following in editor.page?.setEditable(model.isUnlocked && !following && !editor.permissionDenied) }
        .onChange(of: editor.pageReady) { _, _ in editor.page?.setStyle(DocumentEditorStyle.sizes()) }

    }
}

enum TextScaleFactor {
    @MainActor static var current: CGFloat {
        #if os(macOS)
        TextScale.shared.factor
        #else
        1
        #endif
    }
}

/// Text sizes for the editor page, the same as the reader's at the app's text size.
enum DocumentTypography {
    @MainActor static var markerScale: CGFloat { DocumentEditorStyle.sizes()["body"]! / 15 }
    @MainActor static var lineSpacing: CGFloat { 4 * TextScaleFactor.current }
    @MainActor static func font(heading: Int = 0) -> Font {
        #if os(macOS)
        let sizes = DocumentEditorStyle.sizes()
        let key = heading == 0 ? "body" : heading == 1 ? "h1" : heading == 2 ? "h2" : "h3"
        return .system(size: sizes[key]!)
        #else
        return .ambSystem(heading == 0 ? .body : heading == 1 ? .title2 : heading == 2 ? .title3 : .headline)
        #endif
    }
}

enum DocumentEditorStyle {
    @MainActor static func sizes() -> [String: CGFloat] {
        #if os(macOS)
        // One scale for selectable text, SwiftUI fallback paragraphs, markers and the embedded editor.
        let f = TextScale.shared.factor
        return ["body": 15 * f, "h1": 22 * f, "h2": 19 * f, "h3": 16 * f, "code": 13 * f]
        #else
        func size(_ style: UIFont.TextStyle) -> CGFloat { UIFont.preferredFont(forTextStyle: style).pointSize }
        return ["body": size(.body), "h1": size(.title2), "h2": size(.title3), "h3": size(.headline), "code": size(.footnote)]
        #endif
    }
}

/// Simple saved snapshots, without a diff engine. Selection never changes bytes until explicitly confirmed.
struct DocumentVersionChoice: View {
    @Bindable var editor: DocEditorModel
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Saved versions").font(.amb(.headline))
            Picker("Version", selection: Binding(get: { editor.selectedRecovery?.id ?? "latest" }, set: { id in
                Task { await editor.previewVersion(editor.recoveries.first { $0.id == id }) }
            })) {
                Text("Latest saved version").tag("latest")
                ForEach(editor.recoveries) { version in Text("Previous saved: " + (version.title ?? version.createdAt)).tag(version.id) }
            }
            ScrollView { Text(editor.versionPreview ?? "Loading…").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(minHeight: 200)
            if let status = editor.status { Text(status).font(.amb(.caption)) }
            HStack {
                Button("Close") { editor.showingVersions = false }
                Spacer()
                if editor.selectedRecovery != nil {
                    Button("Dismiss previous version") { Task { await editor.resolveVersion(promote: false) } }
                    Button("Keep selected version") { Task { await editor.resolveVersion(promote: true) } }
                } else {
                    Button("Keep latest") { editor.showingVersions = false }
                }
            }.disabled(editor.saving || editor.versionPreview == nil)
        }.padding(24)
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 640, minHeight: 400)
        #else
        .frame(maxWidth: .infinity, minHeight: 300)
        #endif
    }
}


/// Shared iPhone/Mac reconciliation. Review never mutates the shared document.
struct DocumentRemoteReview: View {
    @Bindable var editor: DocEditorModel
    @State private var confirmAccept = false
    @State private var confirmAuthority = false
    @State private var lines: [DocumentReviewDiff.Line] = []
    @State private var selectedDraft: PreservedDocumentSnapshot?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Review changes").font(.amb(.headline))
                Spacer()
                Button("Keep editing") { Task { if await editor.persistReview() { editor.showingReview = false } } }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(versionLabel)
                        .font(.amb(.caption)).accessibilityIdentifier("editor.reviewVersions")
                    comparison
                    mergePreview
                    preservedWork
                    if let status = editor.status { Text(status).font(.amb(.caption)).accessibilityIdentifier("editor.reviewStatus") }
                }
            }
            Button("Refresh latest") { Task { await editor.reconcileRemote() } }.disabled(editor.reconciling)
        }
        .interactiveDismissDisabled(editor.mergeReady)
        .padding(20)
        .frame(minWidth: 280, idealWidth: 760, maxWidth: .infinity, minHeight: 400, idealHeight: 700)
        .task(id: editor.remoteVersion?.id) {
            let local = editor.localReviewText, remote = editor.remoteReviewText
            lines = await Task.detached { DocumentReviewDiff.lines(local: local, latest: remote) }.value
        }
        .confirmationDialog("Replace your working copy with the reviewed latest version?", isPresented: $confirmAccept, titleVisibility: .visible) {
            Button("Preserve local draft and accept latest", role: .destructive) { Task { await editor.acceptLatest() } }
        } message: { Text("Unsaved work will be replaced on the page and retained in Preserved drafts on this device. No shared version is created. Any merge preview is kept separately.") }
        .confirmationDialog("Acquire editing authority?", isPresented: $confirmAuthority, titleVisibility: .visible) {
            Button("Preserve drafts and acquire authority") { Task { await editor.takeOverForMerge() } }
        } message: { Text("Tower currently allows one active editor. This explicit action may end another editor’s authority and create an authority-barrier version. Your draft and preview stay intact and must be reconciled before Save.") }
    }
    private var versionLabel: String {
        let local = editor.localBaseVersion?.description ?? "unknown"
        let latest = editor.remoteVersion?.rowVersion.description ?? local
        return "Local working copy based on v\(local) · Latest shared v\(latest)"
    }
    @ViewBuilder private var comparison: some View {
        if editor.remoteVersion != nil {
            Text("− Local only    + Latest only").font(.amb(.caption))
            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(lines) { line in
                        Text(line.prefix + " " + line.text)
                            .foregroundStyle(line.prefix == "−" ? Color.red : line.prefix == "+" ? Color.green : Color.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.font(.amb(.caption, design: .monospaced)).textSelection(.enabled)
            }
            DisclosureGroup("Full local working copy") {
                Text(editor.localReviewText).textSelection(.enabled)
                Button("Copy local text") { Pasteboard.copy(editor.draftText) }
            }
            DisclosureGroup("Full latest shared version") { Text(editor.remoteReviewText).textSelection(.enabled) }
            HStack {
                Button("Accept latest…") { confirmAccept = true }.disabled(editor.permissionDenied).accessibilityIdentifier("editor.acceptLatest")
                Button("Merge my changes") { Task { await editor.beginMerge() } }
                    .disabled(!editor.canMerge || editor.permissionDenied).accessibilityIdentifier("editor.mergeChanges")
            }
            if !editor.canMerge {
                Text("Common saved base unavailable. Manual review only: copy your work, Accept latest, then edit or paste your resolved text before Save. Automatic merge is disabled.")
                    .font(.amb(.caption)).foregroundStyle(.secondary)
            }
        }
    }
    @ViewBuilder private var mergePreview: some View {
        if editor.mergeReady {
            Divider()
            Text("Merge preview against v\(editor.journal.mergeLatest?.rowVersion.description ?? "unknown")").font(.amb(.headline))
            ForEach(editor.mergeConflicts) { conflict in
                VStack(alignment: .leading, spacing: 8) {
                    Text(conflict.label).font(.amb(.caption).bold())
                    Text("Local: " + conflict.local).textSelection(.enabled)
                    Text("Latest: " + conflict.latest).textSelection(.enabled)
                    HStack {
                        Button("Use local") { Task { await editor.resolveMerge(conflict.id, choice: .local) } }
                        Button("Use latest") { Task { await editor.resolveMerge(conflict.id, choice: .latest) } }
                    }
                }.padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
            TextField("Merged title", text: $editor.mergeTitle).textFieldStyle(.roundedBorder)
                .disabled(!editor.mergeConflicts.isEmpty)
            if editor.previewIsRich {
                Text("The merged result keeps rich formatting. Edit merged result opens it in the normal document editor before you choose Save.").font(.amb(.caption))
                Text(editor.readableMergePreview).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextEditor(text: $editor.mergeText).frame(minHeight: 220).disabled(!editor.mergeConflicts.isEmpty)
                    .accessibilityIdentifier("editor.mergePreview")
            }
            if editor.previewIsStale {
                Text("Latest changed again. Your original draft and this preview are retained. Resolve outstanding overlaps, then reconcile again.").font(.amb(.caption))
                Button("Reconcile preview with latest") { Task { await editor.reconcilePreview() } }
                    .disabled(!editor.mergeConflicts.isEmpty)
            }
            if !editor.concurrentEditing {
                Button("Acquire editing authority for merge…") { confirmAuthority = true }
            } else if editor.needsEditingResume {
                Button("Resume editing") { Task { await editor.takeOverForMerge() } }
            }
            Button("Edit merged result") { Task { await editor.useMergePreview() } }
                .disabled(!editor.mergeConflicts.isEmpty || editor.previewIsStale)
                .accessibilityIdentifier("editor.useMergePreview")
            Text("This prepares a local draft. Save checks your access and the latest shared version before publishing.").font(.amb(.caption))
        }
    }
    @ViewBuilder private var preservedWork: some View {
        if !editor.journal.previousPreviews.isEmpty {
            DisclosureGroup("Earlier merge previews (on this device)") {
                ForEach(editor.journal.previousPreviews) { preview in
                    DisclosureGroup("\(preview.title) · reviewed v\(preview.head.rowVersion)") {
                        Text(editor.readablePreviousPreview(preview)).textSelection(.enabled)
                        Button("Copy earlier preview") { Pasteboard.copy(preview.text) }
                    }
                }
            }
        }
        if !editor.journal.retained.isEmpty {
            Divider()
            DisclosureGroup("Preserved drafts (on this device)") {
                ForEach(editor.journal.retained.reversed()) { draft in
                    Button("\(draft.title) · based on v\(draft.rowVersion)") { selectedDraft = draft }
                }
                if let selectedDraft {
                    Text(selectedDraft.title + "\n\n" + selectedDraft.document.markdown).textSelection(.enabled)
                    Button("Copy preserved text") { Pasteboard.copy(selectedDraft.title + "\n\n" + selectedDraft.document.markdown) }
                    Button("Restore as local draft") { Task { await editor.restorePreserved(selectedDraft) } }
                }
            }
        }
    }
}

#if os(macOS)
enum MacHTMLStarter {
    static let source = """
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>New page</title>
    <style>
      * { box-sizing: border-box }
      body { margin: auto; max-width: 1120px; padding: 4%; display: grid; gap: 16px;
             font: 16px/1.5 system-ui, sans-serif; color: #173938; background: #f5f6f2 }
      header, section, main, aside { border-radius: 14px; padding: clamp(20px, 4vw, 44px); background: white }
      header { background: #124943; color: white; padding-block: 7% }
      aside { background: #deede5 }
      h1, h2, p { margin: 0; pointer-events: none }
      h1 { font-size: clamp(32px, 6vw, 64px); line-height: 1.1; letter-spacing: -.04em }
      h2 { font-size: 22px }
      p { margin-top: 8px }
      .columns { display: grid; grid-template-columns: minmax(0, 2fr) minmax(0, 1fr); gap: 16px }
      @media (max-width: 600px) { .columns { grid-template-columns: 1fr } }
    </style>
    </head>
    <body>
      <header id="hero"><h1>Your headline here</h1><p>Right-click or press and hold a region to add a comment.</p></header>
      <section id="section"><h2>Introduction</h2><p>What should visitors know first?</p></section>
      <div class="columns">
        <main id="main"><h2>Main content</h2><p>Tell your story here.</p></main>
        <aside id="sidebar"><h2>Sidebar</h2><p>Add links or key facts.</p></aside>
      </div>
    </body>
    </html>
    """
}
#endif

struct ArtefactCreateSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let type: ArtefactType
    let workspace: WorkspaceRecord
    let choice: ScopeChoice
    let context: WorkContext
    var sourceThread: ChatTarget? = nil
    @State private var title = ""
    var openHTML: ((FileRecord) -> Void)? = nil
    #if os(macOS)
    @State private var source = MacHTMLStarter.source
    @State private var receipt: AsyncStream<FileRecord>?
    @State private var boundary: WorkspaceBoundary?
    @State private var uploadFailed = false
    #else
    @State private var source = "<!doctype html><html><body><h1>New artefact</h1></body></html>"
    #endif
    @State private var channel: String?
    @State private var error: String?
    @State private var saving = false
    @FocusState private var titleFocused: Bool
    private var canCreate: Bool { !saving && channel != nil && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model.isUnlocked }
    var body: some View {
        #if os(macOS)
        if let receipt {
            VStack {
                HStack {
                    Text(uploadFailed ? "Upload failed. Check the write queue." : "Local preview · Comments available after upload")
                    Spacer()
                    Button("Close") { dismiss() }
                }.padding()
                SandboxedHTMLView(html: source)
            }
            .frame(width: 760, height: 550)
            .task {
                for await file in receipt {
                    guard !Task.isCancelled, model.isUnlocked, boundary == model.selectedWorkspaceBoundary,
                          file.workspaceId == workspace.id, file.channelId == channel, !file.archived else { return }
                    dismiss()
                    openHTML?(file)
                    return
                }
                uploadFailed = true
            }
            .onChange(of: model.selectedWorkspaceBoundary) { _, _ in dismiss() }
            .onChange(of: model.isUnlocked) { _, unlocked in if !unlocked { dismiss() } }
        } else { form }
        #else
        form
        #endif
    }
    private var form: some View {
        AmbFormSheet(
            title: type == .whiteboard ? "New whiteboard" : "New HTML", confirmTitle: "Create", confirmEnabled: canCreate, working: saving,
            error: error, width: type == .html ? 520 : 440, onCancel: { dismiss() }, onConfirm: create
        ) {
            AmbFormTextField(label: "Title", text: $title, focus: $titleFocused)
            AmbFormRow(label: "Channel") {
                Picker("Channel", selection: $channel) {
                    ForEach(choice.channels(in: context)) { Text(choice.channelName($0.id) ?? "Channel").tag(Optional($0.id)) }
                }.disabled(sourceThread != nil || saving)
            }
            if type == .html {
                #if os(macOS)
                DisclosureGroup("Edit HTML source") { sourceEditor }
                #else
                sourceEditor
                #endif
            }
        }
        .onAppear {
            #if os(macOS)
            boundary = model.selectedWorkspaceBoundary
            titleFocused = true
            #endif
            channel = sourceThread?.channelId ?? context.channelId ?? choice.channels(in: context).first?.id
        }
    }
    private var sourceEditor: some View {
        AmbFormRow(label: "HTML") {
            TextEditor(text: $source).font(.amb(.body, design: .monospaced)).frame(minHeight: 240).ambFormEditorBox()
        }
    }
    private func create() {
        guard canCreate, let channel, let staging = model.staging else { return }
        let capturedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines), capturedSource = source
        saving = true; error = nil
        Task {
          defer { saving = false }
          do {
            let association = try await model.goalCreationMetadata(source: sourceThread, workspace: workspace, channelId: channel)
            let name = capturedTitle + (type == .whiteboard ? ".excalidraw" : ".html")
            let token = UUID().uuidString.lowercased()
            let bytes = type == .whiteboard ? try JSONSerialization.data(withJSONObject: BoardScene.empty()) : Data(capturedSource.utf8)
            try bytes.write(to: staging.appendingPathComponent(token), options: .atomic)
            let descriptor: [String: any Sendable] = ["schema_version": 1, "format_version": 1, "type": type == .whiteboard ? "excalidraw" : "html", "editor_id": type == .whiteboard ? "builtin.excalidraw" : "builtin.html"]
            var metadata: [String: any Sendable] = ["artefact": descriptor]
            metadata.merge(association) { _, captured in captured }
            let payload: [String: any Sendable] = ["channel_id": channel, "display_name": name, "file_name": name, "staged": token,
                "content_type": type == .whiteboard ? BoardScene.contentType : "text/html",
                "metadata": metadata]
            let intent = WriteIntent(kind: .fileUpload, targetId: channel, payload: payload)
            #if os(macOS)
            if type == .html {
                let url = staging.appendingPathComponent(token)
                guard let boundary, boundary == model.selectedWorkspaceBoundary, model.isUnlocked,
                      workspace.id == model.selectedWorkspace?.id, workspace.appNpub == model.selectedWorkspace?.appNpub,
                      let writes = model.writes, let connection = model.connection else {
                    try? FileManager.default.removeItem(at: url)
                    error = "Reopen the form in the original workspace."
                    return
                }
                let stream: AsyncStream<FileRecord>
                do { stream = try await writes.submitUpload(intent, connection: connection, workspace: workspace) }
                catch { try? FileManager.default.removeItem(at: url); throw error }
                guard boundary == model.selectedWorkspaceBoundary, model.isUnlocked else { dismiss(); return }
                source = capturedSource
                receipt = stream
                return
            }
            #endif
            if model.submit(intent, in: workspace) { dismiss() }
            else { try? FileManager.default.removeItem(at: staging.appendingPathComponent(token)); error = "The artefact could not be queued. Reopen the form in the original workspace." }
          } catch { self.error = GoalsModel.message(error) }
        }
    }
}
