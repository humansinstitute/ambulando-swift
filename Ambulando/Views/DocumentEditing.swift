import AmbulandoCore
import SwiftUI
import UniformTypeIdentifiers

/// One editing session of a document: the edit lease, the durable draft, Save with Tower's version checks, pasted
/// uploads and the images the editor page shows. The text itself is edited in the page (`DocumentEditorPage`); this
/// model keeps the page's latest document and is the only thing that drafts or saves it.
///
/// - Rich documents (ProseMirror `editor_state`) come back from the page as JSON in which untouched content is the
///   stored JSON; they are checked (`DocumentBody.checkEdited`) and encoded in the representation they came from.
/// - Markdown documents (raw Markdown or a Markdown content model) come back as Markdown with untouched blocks in their
///   stored source, and are saved as Markdown.
/// - Local drafts survive relaunch. Active dirty editors checkpoint to Tower at least every minute when connected.
@MainActor
@Observable
final class DocEditorModel: UploadTokenHost {
    enum Mode: Equatable { case loading, rich, markdown, unavailable(String) }

    private(set) var mode: Mode = .loading
    var title = "" { didSet { if title != oldValue && !loading { markDirty() } } }
    /// The page's latest document (rich: JSON text; Markdown: text). Empty until the first edit.
    private(set) var content = ""
    var formatting = DocumentFormatting()
    var commentRequest: DocumentAnchor?
    var selection: DocumentAnchor?
    private(set) var status: String?
    private(set) var statusTone: Notice.Tone = .info
    private(set) var saving = false
    private(set) var leaseState = "Checking the edit lease…"
    private(set) var dirty = false
    private(set) var pageReady = false
    private(set) var takingOver = false
    private(set) var canTakeover = false
    private(set) var concurrentEditing = false
    private(set) var lastSyncedAt: Date?
    private(set) var recoveries: [DocumentRecovery] = []
    private(set) var reconciling = false
    private(set) var permissionDenied = false
    var followingRemote: Bool { authorityLost && !dirty }
    var showingReview = false
    private(set) var remoteVersion: PreservedDocumentSnapshot?
    private(set) var journal = DocumentReviewJournal()
    private(set) var mergeConflicts: [DocumentMerge.Conflict] = []
    var mergeText = "" { didSet { if !restoringPreview { scheduleReviewPersistence() } } }
    var mergeTitle = "" { didSet { if !restoringPreview { scheduleReviewPersistence() } } }
    private(set) var mergeReady = false
    @ObservationIgnored private var restoringPreview = false
    @ObservationIgnored private var previewGeneration: UInt64 = 0
    @ObservationIgnored private var reviewPersistence: Task<Void, Never>?
    var needsEditingResume: Bool { authorityLost }
    var localBaseVersion: Int? { base?.rowVersion }
    var hasReviewWork: Bool { remoteVersion != nil || !journal.retained.isEmpty || journal.previewText != nil }
    var showingVersions = false
    var versionPreview: String?
    var selectedRecovery: DocumentRecovery?
    private(set) var reviewedHead: DocBodyRecord?
    private var reviewedTitle = ""
    @ObservationIgnored private var baselineBytes: Data?
    @ObservationIgnored private var baselineTitle: String?

    @ObservationIgnored private var editorSessionId = UUID().uuidString.lowercased()
    @ObservationIgnored private var observedLeaseId: String?
    private var authorityLost = false
    private var lifecyclePending = false
    private(set) var threadDetached = false
    private(set) var persistedPublishingHold = false
    var automaticPublishingHeld: Bool { threadDetached || persistedPublishingHold }
    private func refreshPublishingHold() async -> Bool {
        do { persistedPublishingHold = try await store.reader.documentAutomaticPublishingHeld(key: draftKey) }
        catch { persistedPublishingHold = true; setStatus("Could not verify local recovery hold. Automatic publishing remains paused.", .warning) }
        return automaticPublishingHeld
    }
    private func releasePublishingHoldAfterExplicitSave(expectedGeneration: String?) async {
        do {
            _ = try await store.writer.releaseDocumentAutomaticPublishingHold(key: draftKey, expectedGeneration: expectedGeneration)
            _ = await refreshPublishingHold()
            if persistedPublishingHold { setStatus("Source saved; newer local recovery remains held for explicit review.", .warning) }
            startAutosave()
        } catch { persistedPublishingHold = true; setStatus("Source saved; automatic publishing remains held until local recovery state can be updated.", .warning) }
    }
    /// A shared detach never flushes to the source. Explicit Save remains available.
    func resumeAfterThreadReattach() { threadDetached = false; startAutosave() }
    func detachFromThread() {
        threadDetached = true; persistedPublishingHold = true
        autosave?.cancel(); autosave = nil
        setStatus("Detached recovery. Automatic publishing is held; review and use explicit Save to source when ready.", .warning)
        Task { [weak self] in
            guard let self else { return }
            do { try await store.writer.holdDocumentAutomaticPublishing(key: draftKey, renew: true) }
            catch { setStatus("Detached recovery is held in this editor; its durable hold could not be stored. Keep this editor open and retry saving locally.", .error) }
            _ = await checkpoint(); _ = await persistReview()
        }
    }
    @ObservationIgnored private var active = true
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var autosave: Task<Void, Never>?
    /// Upload placeholders this session put into the page; the page's next change event may not have arrived yet.
    private(set) var insertedTokens: [String] = []

    /// The `[[` the person is typing in the page (query text and the range to replace), while a link search is open.
    var wikiQuery: WikiQuery?

    @ObservationIgnored let doc: DocRecord
    @ObservationIgnored let workspace: WorkspaceRecord
    @ObservationIgnored let store: LocalStore
    @ObservationIgnored let connection: ConnectionRecord
    @ObservationIgnored private weak var app: AppModel?
    // These services belong to the editor's captured workspace, not the main window's selection.
    @ObservationIgnored private let saver: DocumentSaver?
    @ObservationIgnored private let uploads: ComposerUploads?
    private var scopeActive: Bool {
        app?.isUnlocked == true && app?.identity.npub == connection.signerNpub && app?.connection?.id == connection.id &&
        app?.connection?.signerNpub == connection.signerNpub && app?.selectedWorkspaceId == workspace.id
    }
    @ObservationIgnored weak var page: DocumentEditorPage?
    /// Opens, creates and picks wiki links for this document; set by the screen that shows the editor.
    @ObservationIgnored weak var wiki: WikiLinkController?
    @ObservationIgnored private var body: DocumentBody?
    @ObservationIgnored private var sourceBytes: Data?
    @ObservationIgnored private var original: JSONValue?
    @ObservationIgnored private var payload: String?
    @ObservationIgnored private var base: (rowVersion: Int, sha: String, object: String)?
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var renew: Task<Void, Never>?
    @ObservationIgnored private var loading = true
    @ObservationIgnored private var editRevision: UInt64 = 0
    @ObservationIgnored private var waitingImages: Set<String> = []
    @ObservationIgnored private var downloadsRequested: Set<String> = []
    @ObservationIgnored private var imagePoll: Task<Void, Never>?

    init(doc: DocRecord, workspace: WorkspaceRecord, store: LocalStore, connection: ConnectionRecord, app: AppModel) {
        self.doc = doc; self.workspace = workspace; self.store = store; self.connection = connection; self.app = app; self.saver = app.saver; self.uploads = app.uploads
    }

    var draftKey: String { DocDraft.key(connectionId: connection.id, workspaceId: workspace.id, docId: doc.id) }

    // MARK: Load

    /// A saved draft wins over the cached body: unsaved work is never replaced by a newer download.
    func load() async {
        let store = store, w = workspace.id, d = doc.id, key = draftKey
        let draft = try? await store.reader.docDraft(key: key)
        let cached = try? await store.reader.docBody(workspaceId: w, docId: d)
        let currentDoc = try? await store.reader.doc(workspaceId: w, id: d)
        guard let source = draft.map({ ($0.body, $0.contentType) }) ?? cached.map({ ($0.bytes, $0.contentType) }) else {
            mode = .unavailable("This document's text is not on this \(Device.name) yet. Go back, unlock and open it again.")
            loading = false
            return
        }
        let decoded = await Task.detached { DocumentBody(bytes: source.0, contentType: source.1) }.value
        body = decoded; sourceBytes = source.0
        do { journal = try await store.reader.documentReview(key: key) }
        catch { setStatus("Saved review data could not be read. The local document draft is retained.", .warning) }
        if let draft { base = (draft.baseRowVersion, draft.baseSha256, draft.baseStorageObjectId); dirty = true; status = draft.lastError }
        else if let cached { base = (cached.docRowVersion, cached.sha256, cached.storageObjectId) }
        if let state = draft?.state, state == .recovery || state == .conflict { statusTone = .warning }
        title = draft?.title ?? currentDoc?.title ?? doc.title
        if let draft {
            let restored = PreservedDocumentSnapshot(title: draft.title, bytes: draft.body, contentType: draft.contentType,
                rowVersion: draft.baseRowVersion, sha256: draft.baseSha256, storageObjectId: draft.baseStorageObjectId)
            if let matching = journal.commonBase(for: restored) { journal.retainBase(matching) }
        }
        if let retainedBase = journal.base,
           retainedBase.rowVersion == base?.rowVersion, retainedBase.sha256 == base?.sha,
           retainedBase.storageObjectId == base?.object, SHA256Hex.of(retainedBase.bytes) == retainedBase.sha256 {
            baselineBytes = retainedBase.bytes; baselineTitle = retainedBase.title
        }
        if draft == nil { baselineBytes = cached?.bytes; baselineTitle = title }
        else if cached?.docRowVersion == draft?.baseRowVersion { baselineBytes = cached?.bytes; baselineTitle = currentDoc?.title }

        switch decoded.editing {
        case .proseMirror:
            original = decoded.editorState
            let state = decoded.editorState ?? .object([("type", .string("doc")), ("content", .array([]))])
            content = state.serializedString()
            payload = Self.payload([("mode", .string("rich")), ("state", state)])
            mode = .rich
        case .markdown, .markdownModel:
            content = decoded.markdown
            payload = Self.payload([("mode", .string("markdown")), ("markdown", .string(decoded.markdown))])
            mode = .markdown
        case .readOnly(let reason):
            mode = .unavailable(reason)
        }
        if let cached, cached.docRowVersion == base?.rowVersion, cached.sha256 == base?.sha {
            journal.retainBase(snapshot(cached, title: baselineTitle ?? title))
            try? await store.writer.saveDocumentReview(journal, key: draftKey)
        }
        restorePreview()
        if await refreshPublishingHold() {
            setStatus("Detached recovery. Automatic publishing is held; review and use explicit Save to source when ready.", .warning)
        }
        loading = false
        if let payload { page?.load(payload) }
    }

    // MARK: Page

    func pageAttached() {
        // A page created again (the screen came back from a linked document) opens on the latest edit, not the stored text.
        if !content.isEmpty { rebuildPayloadFromContent() }
        if let payload { page?.load(payload) }
        WikiEditors.register(self)
    }

    /// The load message for the page, from the latest edit it reported.
    private func rebuildPayloadFromContent() {
        guard !content.isEmpty else { return }
        switch mode {
        case .rich:
            if let state = try? JSONValue.parse(Data(content.utf8)) { payload = Self.payload([("mode", .string("rich")), ("state", state)]) }
        case .markdown:
            payload = Self.payload([("mode", .string("markdown")), ("markdown", .string(content))])
        default: break
        }
    }

    func pageLoaded(ok: Bool, message: String?) {
        pageReady = ok
        if !ok { setStatus(message.map { "The editor could not open this document: \($0)" } ?? "The editor could not open this document.", .error) }
        else {
            #if os(macOS)
            page?.focus()
            #endif
            page?.setEditable(!followingRemote && !permissionDenied && scopeActive)
            // Uploads for this document (also ones that finished while it was closed) apply once the page has it.
            self.uploads?.attach(self)
            wiki?.pushTitles()
            #if DEBUG
            if app?.fixture != nil, ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureDocBridgeProbe") { page?.probeBridge() }
            #endif
        }
    }

    func pageChanged(_ next: String) {
        guard !closed, !loading, next != content else { return }
        content = next
        // A placeholder the page has reported is tracked through `content` from then on (deleting it removes it).
        insertedTokens.removeAll { UploadToken.contains(token: $0, in: next) }
        markDirty()
    }

    func pageError(_ message: String) { setStatus(message, .error) }

    // MARK: Document record links (navigation only; never chat instructions)

    @ObservationIgnored private var mentionLookup: Task<Void, Never>?

    func pageMentionQuery(_ message: [String: Any]) {
        mentionLookup?.cancel()
        guard let range = message["range"] as? [String: Any], let typed = range["query"] as? String else { return }
        let w = workspace.id
        mentionLookup = Task { [weak self] in
            guard let self else { return }
            let query = MentionQuery(typed)
            let canvasOnly = typed.lowercased().hasPrefix("canvas:")
            let canvasText = canvasOnly ? String(typed.dropFirst(7)).trimmingCharacters(in: .whitespaces) : typed
            var rows: [[String: String]] = []
            if query.only == nil || canvasOnly {
                let canvases = (try? await store.reader.canvases(workspaceId: w)) ?? []
                for canvas in canvases where canvasText.isEmpty || canvas.title.localizedCaseInsensitiveContains(canvasText) {
                    var url = URLComponents(); url.path = "/canvas.html"
                    url.queryItems = [URLQueryItem(name: "workspaceid", value: w), URLQueryItem(name: "canvasid", value: canvas.id)]
                    if let link = url.string { rows.append(["id": canvas.id, "label": canvas.title, "detail": "Canvas", "url": link]) }
                }
            }
            if !canvasOnly {
                let records = (try? await store.reader.mentionSuggestions(workspaceId: w, query: query, limit: query.limit)) ?? []
                let ranked = MentionRanking.merge(actors: [], records: records.filter { $0.mention.type != .scope }, query: query)
                rows += ranked.map { ["id": $0.mention.id, "type": $0.mention.type.rawValue, "label": $0.mention.label, "detail": $0.detail] }
            }
            guard !Task.isCancelled, wiki?.isVisible == true, app?.selectedWorkspaceId == w else { return }
            page?.mentionSuggestions(["range": range, "rows": Array(rows.prefix(30))])
        }
    }

    func pageRecordLink(_ message: [String: Any]) {
        let revision = app?.linkRevision
        let kind = message["kind"] as? String, id = message["id"] as? String, link = message["url"] as? String
        Task { [weak self] in
            guard let self, wiki?.isVisible == true, await checkpoint(), wiki?.isVisible == true, revision == app?.linkRevision, app?.selectedWorkspaceId == workspace.id else { return }
            if let kind, let id, !id.isEmpty {
                if kind == "agent" || kind == "person" {
                    pageError("This identity link is saved. Open People to view this person or agent.")
                } else { app?.openRecord(kind: kind, id: id) }
                return
            }
            guard let link, let url = URL(string: link) else { return }
            if url.path == "/flight-deck" { _ = app?.handleAppLink(url); return }
            if let target = DocumentRecordLink.canvas(url, workspaceId: workspace.id) {
                guard (try? await store.reader.canvas(workspaceId: workspace.id, id: target)) != nil else {
                    pageError("This canvas is unavailable or is not saved on this device. Your link and draft are unchanged."); return
                }
                guard revision == app?.linkRevision, wiki?.isVisible == true else { return }
                app?.openRecord(kind: "canvas", id: target)
            } else if url.scheme == nil && url.host == nil && url.path == "/canvas.html" {
                pageError("This canvas link belongs to another workspace or is invalid. Switch workspace to open it.")
            } else if RichLinks.isSafeWeb(url) { app?.browser.open(url) }
        }
    }

    // MARK: Wiki links in the page

    /// A link was opened in the page (`activate`), or the page reported a problem with one.
    func pageWiki(_ message: [String: Any]) {
        switch message["action"] as? String {
        case "activate":
            let id = (message["documentId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let title = (message["title"] as? String) ?? ""
            let range = (message["from"] as? Int).flatMap { from in (message["to"] as? Int).map { WikiEditorRange(from: from, to: $0) } }
            wiki?.activate(WikiTarget(documentId: id, title: title, occurrence: message["occurrence"] as? Int ?? 0, count: message["count"] as? Int ?? 0), range: range)
        case "error":
            if let text = message["message"] as? String { setStatus(text, .warning) }
        default: break
        }
    }

    func pageWikiQuery(_ message: [String: Any]) {
        guard message["active"] as? Bool == true, let from = message["from"] as? Int, let to = message["to"] as? Int else { wikiQuery = nil; return }
        wikiQuery = WikiQuery(text: message["query"] as? String ?? "", range: WikiEditorRange(from: from, to: to))
    }

    typealias WikiBinding = WikiEditorBinding

    /// Binds a created page into this open page and makes the result a durable draft before the creation write is retired.
    func bindWiki(title: String, documentId: String, occurrence: Int?, expectedCount: Int?) async -> WikiBinding {
        guard pageReady, let page, let count = await page.wikiBind(title: title, documentId: documentId, occurrence: occurrence, expectedCount: expectedCount)
        else { return .failed }
        if count > 0 { markDirty() }
        return await WikiEditorBinding.outcome(pageCount: count) { await self.checkpoint() }
    }

    /// Stores the current text as the durable draft. True when nothing is unsaved or the draft was written; false when it
    /// could not be (the caller must not leave, or retire anything that depends on it).
    func checkpoint() async -> Bool {
        guard !closed else { return false }
        if pageReady, let now = await page?.snapshot(), now != content { pageChanged(now) }
        if !dirty { return true }
        return await persistDraft(state: .editing) != nil
    }

    /// The document moved: its drafts and the next save are based on the version the move produced.
    func rebase(rowVersion: Int) {
        if let current = base { base = (rowVersion, current.sha, current.object) }
    }

    /// Back on screen after another document was shown: the lease and upload results are taken up again.
    func reopen() {
        guard pageReady else { return }
        closed = false
        active = true
        holdLease()
        self.uploads?.attach(self)
        WikiEditors.register(self)
    }

    /// The page's process ended; it reloads and gets the latest edit back (the draft, or what it last reported).
    func pageTerminated() {
        pageReady = false
        guard let body else { return }
        if !content.isEmpty {
            switch mode {
            case .rich:
                if let state = try? JSONValue.parse(Data(content.utf8)) {
                    payload = Self.payload([("mode", .string("rich")), ("state", state)])
                }
            case .markdown:
                payload = Self.payload([("mode", .string("markdown")), ("markdown", .string(content))])
            default: break
            }
        } else if body.editing == .proseMirror, let state = body.editorState {
            payload = Self.payload([("mode", .string("rich")), ("state", state)])
        }
        if let payload { page?.load(payload) }
    }

    private func setStatus(_ text: String?, _ tone: Notice.Tone) { status = text; statusTone = tone }

    /// The page's `load` message: the document plus the paste limits of the upload pipeline.
    static func payload(_ fields: [(String, JSONValue)]) -> String {
        let limits = JSONValue.object([("maxFileBytes", .int(ComposerUploads.maxBytes)), ("maxFiles", .int(ComposerUploads.maxItemsPerPaste))])
        return JSONValue.object(fields + [("limits", limits)]).serializedString()
    }

    // MARK: Lease

    func prepareOpening() async -> Bool {
        guard let saver = self.saver, scopeActive else { return false }
        do {
            let lease = try await saver.acquire(connection, workspace, docId: doc.id, editorSessionId: editorSessionId)
            concurrentEditing = lease.documentEditProtocol == TowerAPI.concurrentDocumentEditProtocol
            return true
        } catch {
            if case TowerError.http(let status, _, _) = error, status == 403 {
                permissionDenied = true
                app?.notice = "Read only — you do not have permission to edit this document."
                return false
            }
            return true
        }
    }

    func holdLease() {
        guard let saver = self.saver, scopeActive else { leaseState = "Editing on this \(Device.name). Unlock to save."; return }
        let connection = connection, workspace = workspace, id = doc.id
        renew?.cancel()
        startAutosave()
        renew = Task { [weak self] in
            do {
                guard let self else { return }
                await reconcileRemote()
                guard !authorityLost else { await inspectAuthority(); return }
                let lease = try await saver.acquire(connection, workspace, docId: id, editorSessionId: editorSessionId)
                concurrentEditing = lease.documentEditProtocol == TowerAPI.concurrentDocumentEditProtocol
                leaseState = "You are editing (lease held)."
                recoveries = (try? await saver.recoveries(connection, workspace, docId: id)) ?? []
            } catch {
                self?.leaseState = (error as? LocalizedError)?.errorDescription ?? "Could not take the edit lease; your edits stay on this \(Device.name)."
                if case TowerError.http(let status, _, _) = error, status == 403 {
                    self?.permissionDenied = true; self?.page?.setEditable(false)
                    self?.leaseState = "Read only — you do not have permission to edit this document."
                }
                if error is LeaseError { self?.authorityLost = true; await self?.inspectAuthority(); await self?.reconcileRemote() }
                return
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { return }
                guard let self, scopeActive else { return }
                do { try await saver.renew(connection, workspace, docId: id, editorSessionId: editorSessionId) }
                catch is LeaseError {
                    if await saver.resumeUnchangedSession(connection, workspace, docId: id, editorSessionId: editorSessionId) {
                        leaseState = "You are editing (lease held)."
                        continue
                    }
                    authorityLost = true
                    leaseState = "Editing authority ended. Your draft stays on this device."
                    await inspectAuthority()
                    await reconcileRemote()
                    return
                } catch { leaseState = "Could not renew while offline; your draft stays on this device." }
            }
        }
    }

    /// Ends the session: stops renewing, releases the lease and stops receiving upload results.
    func closeAndReleaseLease() async {
        close(releasingLease: false)
        await saver?.release(connection, workspace, docId: doc.id, editorSessionId: editorSessionId)
    }

    func close(releasingLease: Bool = true) {
        closed = true
        editRevision &+= 1
        previewGeneration &+= 1
        WikiEditors.unregister(self)
        mentionLookup?.cancel()
        debounce?.cancel()
        reviewPersistence?.cancel()
        // Closing callers checkpoint and persist review before retiring this model. No late
        // checkpoint may write over a newly opened editor of the same document.
        active = false
        autosave?.cancel(); autosave = nil
        renew?.cancel()
        imagePoll?.cancel()
        self.uploads?.detach(self)
        guard releasingLease, let saver = self.saver else { return }
        let connection = connection, workspace = workspace, id = doc.id, session = editorSessionId
        Task.detached { await saver.release(connection, workspace, docId: id, editorSessionId: session) }
    }

    private func startAutosave() {
        guard !automaticPublishingHeld, scopeActive, active, autosave == nil else { return }
        autosave = Task { [weak self] in
            let clock = ContinuousClock()
            var deadline = clock.now.advanced(by: .seconds(60))
            while !Task.isCancelled {
                do { try await clock.sleep(until: deadline) } catch { return }
                deadline = deadline.advanced(by: .seconds(60))
                guard let self, active else { return }
                await reconcileRemote()
                if !threadDetached, dirty, !journal.pendingMergedSave, remoteVersion == nil, journal.previewText == nil, !authorityLost, !saving, !takingOver { _ = await save(automatic: true) }
            }
        }
    }

    /// iOS may suspend immediately. Local durability comes first; the cloud flush is best effort.
    /// Pause background saving while a metadata lifecycle command is in flight.
    /// Unlike scene suspension this must never flush a new body over the command's row-version guard.
    func pauseForLifecycle() async -> Bool {
        guard !saving, !takingOver, !reconciling, await checkpoint(), !saving, !takingOver, !reconciling else { return false }
        lifecyclePending = true
        debounce?.cancel(); debounce = nil
        autosave?.cancel(); autosave = nil
        page?.setEditable(false)
        guard await persistReview() else { resumeAfterLifecycle(); return false }
        return true
    }
    func resumeAfterLifecycle() {
        lifecyclePending = false
        page?.setEditable(!followingRemote && !permissionDenied && scopeActive)
        startAutosave()
    }

    func setWindowScopeActive(_ value: Bool) {
        page?.setEditable(value && scopeActive && !followingRemote && !permissionDenied)
        setActive(value)
        if value { holdLease() }
        else { renew?.cancel() }
    }

    func setActive(_ value: Bool) {
        guard !closed else { return }
        active = value
        if value { startAutosave(); Task { [weak self] in await self?.reconcileRemote() } }
        else {
            autosave?.cancel(); autosave = nil
            Task { [weak self] in await self?.flush() }
        }
    }

    func flush() async {
        _ = await checkpoint()
        await persistReview()
        if !threadDetached, dirty, !journal.pendingMergedSave, remoteVersion == nil, journal.previewText == nil, !authorityLost, !saving, !takingOver { _ = await save(automatic: true) }
    }

    private func inspectAuthority() async {
        guard let saver = self.saver else { return }
        do {
            let inspected = try await saver.inspect(connection, workspace, docId: doc.id)
            observedLeaseId = inspected.leaseId
            concurrentEditing = inspected.concurrentSupported
            canTakeover = inspected.supported && !inspected.concurrentSupported
            if inspected.leaseId != nil && !canTakeover && !concurrentEditing {
                leaseState = "Another editor is open. This server does not support safe takeover yet."
            }
        } catch { canTakeover = false }
    }

    /// Explicit confirmation keeps divergent local work as an existing Tower recovery before loading the remote head.
    func takeover() async {
        guard !saving, !takingOver, !reconciling, let saver = self.saver, canTakeover else { return }
        let expected = observedLeaseId
        takingOver = true
        defer { takingOver = false }
        renew?.cancel()
        guard await checkpoint() else { return }
        let revision = editRevision
        if dirty {
            guard let draft = await persistDraft(state: .editing) else { return }
            guard case .recovery = await saver.save(draft, connection: connection, workspace: workspace, editorSessionId: editorSessionId, asRecovery: true),
                  revision == editRevision else {
                setStatus("Takeover paused. Your local draft must be preserved as a cloud recovery first.", .warning)
                return
            }
        }
        let recovery = try? await store.reader.docDraft(key: draftKey)
        let newSession = UUID().uuidString.lowercased()
        do {
            let _ = try await saver.takeover(connection, workspace, docId: doc.id, editorSessionId: newSession, expectedLeaseId: expected)
            guard revision == editRevision else { throw LeaseError.invalid("draft_changed_during_takeover") }
            if let recovery, !(try await store.writer.deleteDocDraft(ifUnchanged: recovery)) { throw LeaseError.invalid("local_draft_changed") }
            guard revision == editRevision else { throw LeaseError.invalid("draft_changed_during_takeover") }
            editorSessionId = newSession
            authorityLost = false; canTakeover = false; observedLeaseId = nil
            guard await loadLatestPage() else {
                authorityLost = true
                await saver.release(connection, workspace, docId: doc.id, editorSessionId: newSession)
                _ = await checkpoint()
                throw LeaseError.invalid("latest_page_not_loaded")
            }
            lastSyncedAt = Date()
            setStatus("Latest cloud version loaded. Earlier local edits are preserved in recovery history.", .success)
            page?.setEditable(true)
            holdLease()
        } catch {
            authorityLost = true
            await saver.release(connection, workspace, docId: doc.id, editorSessionId: newSession)
            _ = await persistDraft(state: .editing)
            setStatus("Takeover did not finish: \(error.localizedDescription). Your recovery draft is retained.", .warning)
            await inspectAuthority()
        }
    }

    /// Refresh only the comparison target. A newer shared save never replaces a working draft.
    func reconcileRemote() async {
        guard !loading, !saving, !takingOver, !reconciling, active, scopeActive, let saver = self.saver else { return }
        reconciling = true
        defer { reconciling = false }
        guard await checkpoint() else { return }
        do {
            let fresh = try await saver.latest(connection, workspace, docId: doc.id)
            observeRemote(fresh.doc, fresh.body)
        } catch { remoteFailure(error) }
    }

    private func observeRemote(_ record: DocRecord, _ cached: DocBodyRecord) {
        guard cached.docRowVersion != base?.rowVersion || cached.sha256 != base?.sha || cached.storageObjectId != base?.object else { return }
        if let current = remoteVersion, current.rowVersion > cached.docRowVersion { return }
        remoteVersion = snapshot(cached, title: record.title)
        setStatus("Newer version available — Review changes. Your local draft is preserved.", .warning)
    }

    private func remoteFailure(_ error: Error) {
        if case TowerError.http(let code, _, _) = error, code == 403 || code == 404 || code == 410 {
            permissionDenied = true
            page?.setEditable(false)
            setStatus(code == 403 ? "Document access was denied. Your local work remains on this device." : "This document is no longer available. Your local work remains on this device.", .warning)
        } else { setStatus("Could not check the latest version. Your draft and review work remain on this device; reconnect to retry.", .warning) }
    }

    private func loadLatestPage() async -> Bool {
        let revision = editRevision
        do {
            guard let cached = try await store.reader.docBody(workspaceId: workspace.id, docId: doc.id),
                  let record = try await store.reader.doc(workspaceId: workspace.id, id: doc.id),
                  cached.docRowVersion == record.rowVersion,
                  try await store.reader.docDraft(key: draftKey) == nil else { return false }
            let decoded = DocumentBody(bytes: cached.bytes, contentType: cached.contentType)
            let nextContent: String
            let nextPayload: String
            let nextMode: Mode
            switch decoded.editing {
            case .proseMirror:
                guard let state = decoded.editorState else { return false }
                nextContent = state.serializedString(); nextMode = .rich
                nextPayload = Self.payload([("mode", .string("rich")), ("state", state)])
            case .markdown, .markdownModel:
                nextContent = decoded.markdown; nextMode = .markdown
                nextPayload = Self.payload([("mode", .string("markdown")), ("markdown", .string(decoded.markdown))])
            case .readOnly: return false
            }
            guard revision == editRevision else { return false }
            loading = true
            body = decoded; sourceBytes = cached.bytes; original = decoded.editorState; content = nextContent; title = record.title
            base = (cached.docRowVersion, cached.sha256, cached.storageObjectId)
            baselineBytes = cached.bytes; baselineTitle = record.title
            payload = nextPayload; mode = nextMode; dirty = false; selection = nil
            loading = false
            page?.load(nextPayload)
            journal.retainBase(snapshot(cached, title: record.title))
            try await store.writer.saveDocumentReview(journal, key: draftKey)
            return true
        } catch { return false }
    }

    func openVersions() async {
        guard let saver = self.saver, !saving, !takingOver else { return }
        do {
            let fresh = try await saver.latest(connection, workspace, docId: doc.id)
            reviewedHead = fresh.body; reviewedTitle = fresh.doc.title
            recoveries = try await saver.recoveries(connection, workspace, docId: doc.id)
            selectedRecovery = nil
            versionPreview = fresh.doc.title + "\n\n" + DocumentBody(bytes: fresh.body.bytes, contentType: fresh.body.contentType).markdown
            showingVersions = true
        } catch { setStatus("Saved versions are unavailable while offline. Your draft is retained.", .warning) }
    }

    func previewVersion(_ recovery: DocumentRecovery?) async {
        guard let saver = self.saver, let head = reviewedHead else { return }
        selectedRecovery = recovery; versionPreview = nil
        do {
            let bytes = head.bytes
            if let recovery {
                let previous = try await saver.recoveryBody(connection, workspace, docId: doc.id, recoveryId: recovery.id)
                guard selectedRecovery?.id == recovery.id else { return }
                versionPreview = (recovery.title ?? "Previous saved version") + "\n\n" + DocumentBody(bytes: previous.bytes, contentType: previous.contentType).markdown
            } else {
                versionPreview = reviewedTitle + "\n\n" + DocumentBody(bytes: bytes, contentType: head.contentType).markdown
            }
        } catch { setStatus("Could not load that saved version. No versions were changed.", .warning) }
    }

    func resolveVersion(promote: Bool) async {
        guard let saver = self.saver, let recovery = selectedRecovery, let head = reviewedHead, !saving, !takingOver, !dirty else {
            setStatus("Preserve current edits before choosing a saved version.", .warning); return
        }
        saving = true
        defer { saving = false }
        let choiceRevision = editRevision
        let choiceSession = authorityLost ? UUID().uuidString.lowercased() : editorSessionId
        do {
            try await saver.resolveRecovery(connection, workspace, docId: doc.id, recoveryId: recovery.id, promote: promote, head: head, editorSessionId: choiceSession)
            let _ = try await saver.latest(connection, workspace, docId: doc.id)
            recoveries = try await saver.recoveries(connection, workspace, docId: doc.id)
            if promote {
                guard choiceRevision == editRevision else {
                    authorityLost = true; renew?.cancel()
                    await saver.release(connection, workspace, docId: doc.id, editorSessionId: choiceSession)
                    _ = await checkpoint()
                    setStatus("Selected version kept. New local edits are retained separately on this device.", .warning)
                    return
                }
                editorSessionId = choiceSession
                authorityLost = false; canTakeover = false; observedLeaseId = nil
                guard await loadLatestPage() else {
                    authorityLost = true
                    await saver.release(connection, workspace, docId: doc.id, editorSessionId: choiceSession)
                    _ = await checkpoint()
                    setStatus("Version kept, but the page could not refresh. Current local text is retained.", .warning)
                    return
                }
                page?.setEditable(true)
                holdLease()
            }
            showingVersions = false
            setStatus(promote ? "Selected version kept. Other saved versions remain in history." : "Previous version dismissed. Latest saved document is unchanged.", .success)
        } catch {
            if choiceSession != editorSessionId { await saver.release(connection, workspace, docId: doc.id, editorSessionId: choiceSession) }
            setStatus("The choice could not be applied. Another editor may be active or the latest version changed. Take over if needed, then reopen Saved versions. Both versions are retained.", .warning)
        }
    }

    // MARK: Preserved drafts and explicit remote review

    private func snapshot(_ cached: DocBodyRecord, title: String) -> PreservedDocumentSnapshot {
        PreservedDocumentSnapshot(title: title, bytes: cached.bytes, contentType: cached.contentType,
                         rowVersion: cached.docRowVersion, sha256: cached.sha256, storageObjectId: cached.storageObjectId)
    }
    private func workingSnapshot() async -> PreservedDocumentSnapshot? {
        guard await checkpoint(), let base, let body else { return nil }
        if dirty {
            guard let draft = try? await store.reader.docDraft(key: draftKey) else { return nil }
            return PreservedDocumentSnapshot(title: draft.title, bytes: draft.body, contentType: draft.contentType,
                                    rowVersion: draft.baseRowVersion, sha256: draft.baseSha256, storageObjectId: draft.baseStorageObjectId)
        }
        return PreservedDocumentSnapshot(title: title, bytes: sourceBytes ?? Data(), contentType: body.contentType,
                                rowVersion: base.rowVersion, sha256: base.sha, storageObjectId: base.object)
    }
    func openReview() async {
        guard !saving, !takingOver else { return }
        await reconcileRemote()
        guard await checkpoint() else { return }
        restorePreview()
        showingReview = true
    }
    private func scheduleReviewPersistence() {
        previewGeneration &+= 1
        reviewPersistence?.cancel()
        reviewPersistence = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            await self?.persistReview()
        }
    }
    @discardableResult
    func persistReview() async -> Bool {
        guard !closed else { return false }
        if mergeReady { journal.previewText = mergeText; journal.previewTitle = mergeTitle }
        do { try await store.writer.saveDocumentReview(journal, key: draftKey); return true }
        catch {
            setStatus("Review work could not be stored. Keep this page open and copy the preview before leaving.", .error)
            return false
        }
    }
    private func restorePreview() {
        restoringPreview = true
        defer { restoringPreview = false }
        mergeReady = journal.previewText != nil
        mergeText = journal.previewText ?? ""; mergeTitle = journal.previewTitle ?? ""
        if let b = journal.mergeBase, let l = journal.mergeLocal, let r = journal.mergeLatest,
           let result = try? DocumentMerge.merge(base: b, local: l, latest: r,
                choices: journal.choices.compactMapValues(DocumentMerge.Choice.init(rawValue:))) {
            mergeConflicts = result.conflicts
        }
    }
    var localReviewText: String { title + "\n\n" + draftText }
    var remoteReviewText: String { remoteVersion.map { $0.title + "\n\n" + $0.document.markdown } ?? "Latest shared version has not changed." }
    var canMerge: Bool {
        guard let b = journal.base, b.rowVersion == base?.rowVersion, b.sha256 == base?.sha,
              b.storageObjectId == base?.object else { return false }
        return SHA256Hex.of(b.bytes) == b.sha256
    }
    var previewIsRich: Bool { journal.mergeLatest?.document.editing == .proseMirror }
    var readableMergePreview: String {
        if previewIsRich, let state = try? JSONValue.parse(Data(mergeText.utf8)) { return ProseMirrorMarkdown.markdown(state) }
        return mergeText
    }
    func readablePreviousPreview(_ preview: PreservedMergePreview) -> String {
        if preview.head.document.editing == .proseMirror {
            guard let state = try? JSONValue.parse(Data(preview.text.utf8)) else { return "An incomplete preview is preserved. Copy it for recovery." }
            return ProseMirrorMarkdown.markdown(state)
        }
        return preview.text
    }
    var previewIsStale: Bool {
        guard let preview = journal.mergeLatest, let remoteVersion else { return false }
        return preview.rowVersion != remoteVersion.rowVersion || preview.sha256 != remoteVersion.sha256
    }

    /// No network mutation or lease acquisition: accepting an existing version never publishes a version.
    func acceptLatest() async {
        guard !saving, !takingOver, !reconciling, let saver = self.saver, let reviewed = remoteVersion else { return }
        reconciling = true
        defer { reconciling = false }
        guard let original = await workingSnapshot() else { return }
        let revision = editRevision
        do {
            journal.preserve(original)
            preserveRawPreview()
            if let preview = try? encodedPreview() { journal.preserve(preview) }
            try await store.writer.saveDocumentReview(journal, key: draftKey)
            let fresh = try await saver.latest(connection, workspace, docId: doc.id)
            guard reviewed.matches(fresh.body), reviewed.title == fresh.doc.title else {
                observeRemote(fresh.doc, fresh.body)
                setStatus("The shared version changed again. Review it before accepting. Your work is retained.", .warning); return
            }
            guard revision == editRevision, fresh.body.docRowVersion >= (base?.rowVersion ?? 0) else { return }
            let next = snapshot(fresh.body, title: fresh.doc.title)
            guard next.document.isEditable else { throw DocumentEditError.unsupported }
            if let draft = try await store.reader.docDraft(key: draftKey) {
                guard draft.body == original.bytes, draft.title == original.title,
                      try await store.writer.deleteDocDraft(ifUnchanged: draft) else { return }
                guard revision == editRevision else { _ = await checkpoint(); return }
            }
            install(next, dirty: false)
            remoteVersion = nil
            journal.retainBase(next); journal.pendingMergedSave = false
            // The accepted page can edit/save normally; the replaced preview is an accessible archived copy.
            journal.previewText = nil; journal.previewTitle = nil
            mergeReady = false; mergeConflicts = []
            try await store.writer.saveDocumentReview(journal, key: draftKey)
            showingReview = false
            setStatus("Latest shared version accepted. Previous local work remains in Preserved drafts. No version was created.", .success)
        } catch { remoteFailure(error) }
    }

    /// Common base is mandatory. No two-way comparison is ever promoted to an automatic merge.
    func beginMerge() async {
        guard canMerge, let b = journal.base, let r = remoteVersion, let l = await workingSnapshot() else {
            setStatus("Common saved base unavailable. Manual review only; copy the versions and resolve them explicitly.", .warning); return
        }
        guard !closed else { return }
        journal.preserve(l)
        // Keep even incomplete/invalid source edits before deliberately starting another merge.
        preserveRawPreview()
        if let preview = try? encodedPreview() { journal.preserve(preview) }
        journal.reviewOriginal = l
        journal.mergeBase = b; journal.mergeLocal = l; journal.mergeLatest = r; journal.choices = [:]
        await generatePreview()
    }
    func resolveMerge(_ conflict: String, choice: DocumentMerge.Choice) async {
        journal.choices[conflict] = choice.rawValue
        await generatePreview()
    }
    private func generatePreview() async {
        guard let b = journal.mergeBase, let l = journal.mergeLocal, let r = journal.mergeLatest else { return }
        previewGeneration &+= 1
        let generation = previewGeneration
        do {
            let result = try await Task.detached(priority: .userInitiated) { [choices = journal.choices] in
                try DocumentMerge.merge(base: b, local: l, latest: r,
                    choices: choices.compactMapValues(DocumentMerge.Choice.init(rawValue:)))
            }.value
            guard !closed, generation == previewGeneration else { return }
            let decoded = DocumentBody(bytes: result.bytes, contentType: result.contentType)
            restoringPreview = true
            mergeTitle = result.title
            mergeText = decoded.editorState?.serializedString() ?? decoded.markdown
            mergeConflicts = result.conflicts; mergeReady = true
            journal.previewText = mergeText; journal.previewTitle = mergeTitle
            restoringPreview = false
            await persistReview()
        } catch { setStatus("These stored formats cannot be merged safely. Manual review only; original versions are retained.", .warning) }
    }
    private func encodedPreview() throws -> PreservedDocumentSnapshot {
        guard mergeReady, let target = journal.mergeLatest else { throw DocumentEditError.unsupported }
        let template = target.document
        let encoded: (bytes: Data, contentType: String)
        if template.editing == .proseMirror {
            let state = try JSONValue.parse(Data(mergeText.utf8))
            try DocumentBody.checkEdited(state, original: template.editorState)
            // Rebuild from the structurally merged envelope, preserving its unknown metadata too.
            if let b = journal.mergeBase, let l = journal.mergeLocal {
                let result = try DocumentMerge.merge(base: b, local: l, latest: target,
                    choices: journal.choices.compactMapValues(DocumentMerge.Choice.init(rawValue:)))
                encoded = try DocumentBody(bytes: result.bytes, contentType: result.contentType).encoded(editorState: state)
            } else { encoded = try template.encoded(editorState: state) }
        } else if let b = journal.mergeBase, let l = journal.mergeLocal {
            let result = try DocumentMerge.merge(base: b, local: l, latest: target,
                choices: journal.choices.compactMapValues(DocumentMerge.Choice.init(rawValue:)))
            encoded = try DocumentBody(bytes: result.bytes, contentType: result.contentType).encoded(markdown: mergeText)
        } else { encoded = try template.encoded(markdown: mergeText) }
        return PreservedDocumentSnapshot(title: mergeTitle, bytes: encoded.bytes, contentType: encoded.contentType,
                                rowVersion: target.rowVersion, sha256: target.sha256, storageObjectId: target.storageObjectId)
    }
    private func preserveRawPreview() {
        guard mergeReady, let head = journal.mergeLatest else { return }
        if !journal.previousPreviews.contains(where: { $0.text == mergeText && $0.title == mergeTitle && $0.head == head }) {
            journal.previousPreviews.append(PreservedMergePreview(title: mergeTitle, text: mergeText, head: head))
        }
    }
    func reconcilePreview() async {
        guard mergeConflicts.isEmpty, let oldHead = journal.mergeLatest, let latest = remoteVersion else { return }
        do {
            let preview = try encodedPreview()
            preserveRawPreview()
            journal.preserve(preview)
            journal.mergeBase = oldHead; journal.mergeLocal = preview; journal.mergeLatest = latest; journal.choices = [:]
            await generatePreview()
        } catch { setStatus("Preview is invalid. Correct it or copy it before reconciling. Your original draft is retained.", .warning) }
    }
    /// Explicit authority action for current exclusive-lease Tower. It preserves the working page and preview.
    func takeOverForMerge() async {
        guard mergeReady || concurrentEditing, !takingOver, !saving, let saver = self.saver else { return }
        guard await checkpoint() else { return }
        await persistReview()
        takingOver = true
        defer { takingOver = false }
        renew?.cancel()
        let session = UUID().uuidString.lowercased()
        do {
            let inspection = try await saver.inspect(connection, workspace, docId: doc.id)
            concurrentEditing = inspection.concurrentSupported
            if !inspection.concurrentSupported, dirty {
                guard let draft = await persistDraft(state: .editing),
                      case .recovery(let recoveryId, _) = await saver.save(draft, connection: connection, workspace: workspace,
                          editorSessionId: editorSessionId, asRecovery: true), recoveryId != nil else {
                    setStatus("Legacy takeover paused until the local draft is preserved in cloud recovery. Your draft and preview remain on this device.", .warning)
                    return
                }
            }
            guard !closed else { return }
            if inspection.concurrentSupported {
                try await saver.acquire(connection, workspace, docId: doc.id, editorSessionId: session)
            } else if let lease = inspection.leaseId {
                guard inspection.supported else { throw LeaseError.invalid("takeover_not_available") }
                let fresh = try await saver.takeover(connection, workspace, docId: doc.id, editorSessionId: session, expectedLeaseId: lease)
                observeRemote(fresh.0, fresh.1)
            } else { try await saver.acquire(connection, workspace, docId: doc.id, editorSessionId: session) }
            guard !closed else {
                await saver.release(connection, workspace, docId: doc.id, editorSessionId: session)
                return
            }
            let previousSession = editorSessionId
            editorSessionId = session; authorityLost = false
            await saver.release(connection, workspace, docId: doc.id, editorSessionId: previousSession)
            leaseState = "You are editing (lease held)."
            // The barrier itself may have advanced the reviewed version; it must be reconciled as well.
            setStatus(concurrentEditing ? "Concurrent editing ready. Review the preview, then edit the merged result and Save." : "Editing authority acquired. Refresh and reconcile the preview before using it. Tower may create an authority-barrier version.", .warning)
            holdLease()
        } catch { setStatus("Could not acquire editing authority. Original draft and merge preview are retained: \(error.localizedDescription)", .warning) }
    }
    /// Apply to the ordinary editor only after all overlaps are resolved and head/authority are rechecked.
    /// This creates a durable local draft; normal Save still performs a fresh preflight and server CAS.
    func useMergePreview() async {
        guard mergeReady, mergeConflicts.isEmpty, !saving, !takingOver, !reconciling,
              let target = journal.mergeLatest, let saver = self.saver else { return }
        reconciling = true
        defer { reconciling = false }
        do {
            guard let original = await workingSnapshot() else { return }
            let revision = editRevision
            let preview = try encodedPreview()
            if let reviewed = journal.reviewOriginal, reviewed.bytes != original.bytes || reviewed.title != original.title {
                journal.preserve(original); journal.preserve(preview); preserveRawPreview()
                try await store.writer.saveDocumentReview(journal, key: draftKey)
                setStatus("Your local document changed while review was open. Start Merge my changes again; original and preview work are preserved.", .warning)
                return
            }
            journal.preserve(original); journal.preserve(preview)
            try await store.writer.saveDocumentReview(journal, key: draftKey)
            let fresh = try await saver.latest(connection, workspace, docId: doc.id)
            guard target.matches(fresh.body), target.title == fresh.doc.title else {
                observeRemote(fresh.doc, fresh.body)
                setStatus("Shared version changed during review. Reconcile preview with latest; original and merged work are preserved.", .warning); return
            }
            guard revision == editRevision else { return }
            let draft = DocDraft(connectionId: connection.id, workspaceId: workspace.id, docId: doc.id,
                                 title: preview.title, body: preview.bytes, contentType: preview.contentType,
                                 baseRowVersion: target.rowVersion, baseSha256: target.sha256, baseStorageObjectId: target.storageObjectId, state: .editing)
            if let current = try await store.reader.docDraft(key: draftKey) {
                guard current.body == original.bytes, current.title == original.title,
                      try await store.writer.replaceDocDraft(ifUnchanged: current, with: draft) else { return }
            } else { guard try await store.writer.insertDocDraftIfAbsent(draft) else { return } }
            guard revision == editRevision else { _ = await checkpoint(); return }
            install(preview, dirty: true)
            baselineBytes = target.bytes; baselineTitle = target.title
            journal.retainBase(target); journal.previewText = nil; journal.previewTitle = nil; journal.pendingMergedSave = true
            mergeReady = false; remoteVersion = nil
            try await store.writer.saveDocumentReview(journal, key: draftKey)
            showingReview = false
            setStatus("Merged draft ready. Review it in the editor, then Save to publish the next version. Editing authority is still required.", .info)
        } catch { setStatus("Merge preview could not be applied: \(error.localizedDescription). Both drafts are retained.", .warning) }
    }
    func restorePreserved(_ snapshot: PreservedDocumentSnapshot) async {
        guard !saving, !takingOver, let current = await workingSnapshot() else { return }
        journal.preserve(current)
        let revision = editRevision
        do {
            try await store.writer.saveDocumentReview(journal, key: draftKey)
            guard revision == editRevision else { return }
            let draft = DocDraft(connectionId: connection.id, workspaceId: workspace.id, docId: doc.id,
                title: snapshot.title, body: snapshot.bytes, contentType: snapshot.contentType,
                baseRowVersion: snapshot.rowVersion, baseSha256: snapshot.sha256, baseStorageObjectId: snapshot.storageObjectId, state: .editing)
            if let saved = try await store.reader.docDraft(key: draftKey) {
                guard revision == editRevision, saved.body == current.bytes, saved.title == current.title,
                      try await store.writer.replaceDocDraft(ifUnchanged: saved, with: draft) else { return }
            } else { guard revision == editRevision, try await store.writer.insertDocDraftIfAbsent(draft) else { return } }
            guard revision == editRevision else { _ = await checkpoint(); return }
            if let common = journal.commonBase(for: snapshot) { journal.retainBase(common) }
            install(snapshot, dirty: true)
            try await store.writer.saveDocumentReview(journal, key: draftKey)
            showingReview = false
            await reconcileRemote()
        } catch { setStatus("Preserved draft could not be restored. Current work is retained.", .warning) }
    }
    /// Installs a historical body as a new draft against the head explicitly fetched now.
    /// Current work is retained before any replacement; normal Save keeps lease/hash/race checks.
    func restoreCanonical(_ version: DocumentVersion) async -> Bool {
        guard let bytes = version.bytes, !saving, !takingOver, !reconciling, !permissionDenied,
              let current = await workingSnapshot(), scopeActive, let saver = self.saver else { return false }
        reconciling = true
        defer { reconciling = false }
        let revision = editRevision
        do {
            let latest = try await saver.latest(connection, workspace, docId: doc.id)
            guard revision == editRevision, scopeActive else { return false }
            journal.preserve(current)
            preserveRawPreview()
            if let preview = try? encodedPreview() { journal.preserve(preview) }
            journal.retainBase(snapshot(latest.body, title: latest.doc.title))
            try await store.writer.saveDocumentReview(journal, key: draftKey)
            let replacement = PreservedDocumentSnapshot(title: version.title, bytes: bytes, contentType: version.contentType,
                rowVersion: latest.body.docRowVersion, sha256: latest.body.sha256, storageObjectId: latest.body.storageObjectId)
            guard replacement.document.isEditable else { return false }
            let draft = DocDraft(connectionId: connection.id, workspaceId: workspace.id, docId: doc.id,
                title: version.title, body: bytes, contentType: version.contentType,
                baseRowVersion: latest.body.docRowVersion, baseSha256: latest.body.sha256, baseStorageObjectId: latest.body.storageObjectId, state: .editing)
            if let saved = try await store.reader.docDraft(key: draftKey) {
                guard revision == editRevision, saved.body == current.bytes, saved.title == current.title,
                      try await store.writer.replaceDocDraft(ifUnchanged: saved, with: draft) else { return false }
            } else { guard try await store.writer.insertDocDraftIfAbsent(draft) else { return false } }
            guard revision == editRevision else { _ = await checkpoint(); return false }
            install(replacement, dirty: true)
            journal.pendingMergedSave = true
            remoteVersion = nil
            journal.previewText = nil; journal.previewTitle = nil
            mergeReady = false; mergeConflicts = []
            showingReview = false
            try await store.writer.saveDocumentReview(journal, key: draftKey)
            setStatus("Historical version restored as a draft. Review it, then Save to publish a new shared version. Your previous work is retained in Review changes.", .info)
            return true
        } catch { setStatus("Could not restore history. Your current work is retained: \(error.localizedDescription)", .warning); return false }
    }

    private func install(_ snapshot: PreservedDocumentSnapshot, dirty: Bool) {
        let decoded = snapshot.document
        loading = true
        body = decoded; sourceBytes = snapshot.bytes; original = decoded.editorState
        title = snapshot.title; content = decoded.editorState?.serializedString() ?? decoded.markdown
        mode = decoded.editorState == nil ? .markdown : .rich
        base = (snapshot.rowVersion, snapshot.sha256, snapshot.storageObjectId)
        baselineBytes = snapshot.bytes; baselineTitle = snapshot.title
        self.dirty = dirty; selection = nil; editRevision &+= 1
        if let state = decoded.editorState { payload = Self.payload([("mode", .string("rich")), ("state", state)]) }
        else { payload = Self.payload([("mode", .string("markdown")), ("markdown", .string(content))]) }
        loading = false
        if let payload { page?.load(payload) }
    }

    // MARK: Formatting

    func command(_ name: String, _ args: [String: String] = [:]) { guard !followingRemote, !permissionDenied, scopeActive else { return }; page?.command(name, args) }

    /// Capture before comments take focus; save first so the anchor refers to canonical content.
    func commentAnchor(_ selected: DocumentAnchor) async -> DocumentAnchor? {
        if let now = await page?.snapshot() { pageChanged(now) }
        if dirty, !(await save(automatic: true)) { return nil }
        guard let cached = try? await store.reader.docBody(workspaceId: workspace.id, docId: doc.id) else { return nil }
        let body = DocumentBody(bytes: cached.bytes, contentType: cached.contentType)
        if let state = body.editorState, DocumentAnchors.selectedText(selected, in: state) == selected.quote {
            return DocumentAnchor(quote: selected.quote, from: selected.from, to: selected.to, version: cached.docRowVersion)
        }
        let spans = body.editorState.map(DocumentAnchors.spans)
            ?? DocumentAnchors.markdownSpans(body.markdown, blocks: DocumentRender.blocks(body))
        guard let resolved = DocumentAnchors.resolve(selected, in: spans) else {
            setStatus("That selection cannot be located in the saved document. Select a passage within a paragraph and try again.", .warning)
            return nil
        }
        return resolved.span.anchor(resolved.range, version: cached.docRowVersion)
    }

    // MARK: Draft persistence

    private func markDirty() {
        guard !closed else { return }
        editRevision &+= 1
        dirty = true
        if !saving, statusTone != .warning && statusTone != .error { setStatus("Saving locally…", .info) }
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            _ = await self?.persistDraft(state: .editing)
        }
    }

    /// Encodes the current edit (off the main actor) and stores it as the durable draft.
    @discardableResult
    func persistDraft(state draftState: DocDraft.State) async -> DocDraft? {
        await persistSnapshot(state: draftState)?.0
    }

    private func persistSnapshot(state draftState: DocDraft.State) async -> (DocDraft, UInt64)? {
        if pageReady, let now = await page?.snapshot(), now != content { pageChanged(now) }
        guard !closed, let body, let base, dirty else { return nil }
        if threadDetached {
            do { try await store.writer.holdDocumentAutomaticPublishing(key: draftKey); persistedPublishingHold = true }
            catch { setStatus("Local recovery hold could not be stored. Keep this editor open.", .error); return nil }
        } else { _ = await refreshPublishingHold() }
        let revision = editRevision
        let mode = mode, content = content, original = original, title = title, sourceBytes = sourceBytes
        let identity = (connection.id, workspace.id, doc.id)
        let encoded: Result<(Data, String), Error> = await Task.detached {
            do {
                switch mode {
                case .markdown:
                    if content == body.markdown, let sourceBytes { return .success((sourceBytes, body.contentType)) }
                    let r = try body.encoded(markdown: content)
                    return .success((r.bytes, r.contentType))
                case .rich:
                    let state = try JSONValue.parse(Data(content.utf8))
                    try DocumentBody.checkEdited(state, original: original)
                    if state == body.editorState, let sourceBytes { return .success((sourceBytes, body.contentType)) }
                    let r = try body.encoded(editorState: state)
                    return .success((r.bytes, r.contentType))
                default:
                    throw DocumentEditError.unsupported
                }
            } catch { return .failure(error) }
        }.value
        switch encoded {
        case .failure(let error):
            setStatus((error as? LocalizedError)?.errorDescription ?? "This edit could not be encoded without loss, so it was not saved.", .error)
            return nil
        case .success(let bytes):
            // Encoding can yield while typing or another save advances the base. The newer checkpoint wins.
            guard !closed, revision == editRevision, self.base?.rowVersion == base.rowVersion,
                  self.base?.sha == base.sha, self.base?.object == base.object else { return nil }
            let draft = DocDraft(connectionId: identity.0, workspaceId: identity.1, docId: identity.2, title: title,
                                 body: bytes.0, contentType: bytes.1, baseRowVersion: base.rowVersion, baseSha256: base.sha,
                                 baseStorageObjectId: base.object, state: automaticPublishingHeld ? .recovery : draftState,
                                 lastError: automaticPublishingHeld ? "Detached recovery; automatic publishing held. Use explicit Save to source." : nil)
            do { try await store.writer.saveDocDraft(draft) } catch {
                setStatus("Your edits could not be stored on this \(Device.name): \(error.localizedDescription)", .error)
                return nil
            }
            if !saving, statusTone != .warning && statusTone != .error { setStatus("Saved locally; waiting to sync.", .info) }
            return (draft, revision)
        }
    }

    /// Saves through Tower (lease, expected version). True when Tower made it the canonical version.
    func save(automatic: Bool = false) async -> Bool {
        let reviewedHold = try? await store.reader.documentPublishingHoldGeneration(key: draftKey)
        if automatic, await refreshPublishingHold() { return false }
        guard !lifecyclePending else { return false }
        guard scopeActive, !closed, !saving, !takingOver, !reconciling, !permissionDenied, let saver = self.saver else { return false }
        saving = true
        defer { saving = false }
        guard await checkpoint() else { return false }
        // Opening review is not authority to publish an unresolved/stale draft.
        do {
            let fresh = try await saver.latest(connection, workspace, docId: doc.id)
            observeRemote(fresh.doc, fresh.body)
            if let retained = try await store.reader.docDraft(key: draftKey), retained.title == fresh.doc.title,
               SHA256Hex.of(retained.body) == fresh.body.sha256 {
                // A previous successful response may have been lost. Let DocumentSaver acknowledge
                // the identical canonical snapshot without another mutation or forced review.
                remoteVersion = nil
            }
        } catch { remoteFailure(error); return false }
        guard remoteVersion == nil, journal.previewText == nil else {
            setStatus("Review the newer version or finish the merge preview before saving. Your work is retained.", .warning)
            return false
        }
        guard !authorityLost else {
            setStatus("Saved locally; editing authority ended. Use Review changes to preserve and reconcile your work, then explicitly acquire editing authority.", .warning)
            await inspectAuthority()
            return false
        }
        debounce?.cancel()
        // Take the page's document as it is right now (a pause-in-typing event may not have arrived yet).
        if let now = await page?.snapshot(), now != content, !loading {
            pageChanged(now)
        }
        guard !UploadToken.contains(in: uploadText) else { setStatus(ComposerUploadError.unresolved.localizedDescription, .warning); return false }
        guard let (draft, submittedRevision) = await persistSnapshot(state: .editing) else {
            if !dirty {
                setStatus("No changes to save.", .info)
                if !automatic { await releasePublishingHoldAfterExplicitSave(expectedGeneration: reviewedHold) }
            }
            return !dirty
        }
        if automatic, await refreshPublishingHold() { return false }
        setStatus("Saving…", .info)
        let result = await saver.save(draft, connection: connection, workspace: workspace, editorSessionId: editorSessionId)
        guard !closed else { return false } // Saver already finished its exact durable snapshot; no retired-model writes.
        switch result {
        case .saved(let savedDoc, let saved):
            base = (saved.docRowVersion, saved.sha256, saved.storageObjectId)
            baselineBytes = saved.bytes; baselineTitle = savedDoc.title
            journal.retainBase(snapshot(saved, title: savedDoc.title)); journal.pendingMergedSave = false
            try? await store.writer.saveDocumentReview(journal, key: draftKey)
            let timestamp = ISO8601DateFormatter()
            timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            lastSyncedAt = timestamp.date(from: saved.fetchedAt) ?? ISO8601DateFormatter().date(from: saved.fetchedAt)
            dirty = editRevision != submittedRevision
            if dirty {
                _ = await persistDraft(state: .editing)
                setStatus("Latest edits saved locally; earlier changes synced.", .info)
            } else {
                setStatus("Saved.", .success)
                if !automatic { await releasePublishingHoldAfterExplicitSave(expectedGeneration: reviewedHold) }
            }
            return !dirty
        case .recovery(_, let message):
            if let fresh = try? await saver.latest(connection, workspace, docId: doc.id) { observeRemote(fresh.doc, fresh.body) }
            setStatus(message, .warning)
            return false
        case .leaseHeld(let message):
            authorityLost = true
            setStatus(message, .warning)
            await inspectAuthority()
            return false
        case .notSaved(let message):
            if await saver.sessionLost(connection, workspace, docId: doc.id, editorSessionId: editorSessionId) {
                authorityLost = !(await saver.resumeUnchangedSession(connection, workspace, docId: doc.id, editorSessionId: editorSessionId))
            }
            setStatus(message, .warning)
            await inspectAuthority()
            return false
        }
    }

    /// Drops the local draft (the user chose the stored version over their unsaved edit).
    func discardDraft() async {
        let reviewedHold = try? await store.reader.documentPublishingHoldGeneration(key: draftKey)
        debounce?.cancel()
        editRevision &+= 1 // Fence detached encoders already in flight before the explicit discard.
        if let retained = try? await store.reader.docDraft(key: draftKey) {
            _ = try? await store.writer.deleteDocDraft(ifUnchanged: retained)
        }
        dirty = false
        await releasePublishingHoldAfterExplicitSave(expectedGeneration: reviewedHold)
    }

    /// The edit as text, for "Copy my text" when a save could not go through.
    var draftText: String {
        switch mode {
        case .markdown: return content.isEmpty ? (body?.markdown ?? "") : content
        case .rich:
            guard let state = content.isEmpty ? body?.editorState : try? JSONValue.parse(Data(content.utf8)) else { return "" }
            return ProseMirrorMarkdown.markdown(state)
        default: return ""
        }
    }

    // MARK: Images in the page

    func pageNeedsImage(_ objectId: String) {
        guard UUID(uuidString: objectId) != nil else { return }
        waitingImages.insert(objectId.lowercased())
        deliverImages()
    }

    /// Sends the page every image it asked for that is now in the file cache, asks once for downloads of the rest, and
    /// checks again every second for a minute (a download lands in the cache without any other signal).
    func deliverImages() {
        guard scopeActive, let app, let cache = app.fileCache else { return }
        for id in waitingImages {
            if let file = cache.attachment(workspaceId: workspace.id, objectId: id) {
                waitingImages.remove(id)
                Task { [weak self] in
                    guard let url = await Task.detached(priority: .userInitiated, operation: { DocumentEditorImages.dataURL(file) }).value else { return }
                    self?.page?.setImage(id, dataURL: url)
                }
            } else if app.isUnlocked, !downloadsRequested.contains(id) {
                downloadsRequested.insert(id)
                app.downloadAttachment(id, in: workspace)
            }
        }
        guard !waitingImages.isEmpty, imagePoll == nil else { return }
        imagePoll = Task { [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, !self.waitingImages.isEmpty else { break }
                self.deliverImages()
            }
            self?.imagePoll = nil
        }
    }

    // MARK: Pasted files (sol doc rich paste → native upload pipeline)

    /// The page announced a paste: files over the upload limit or past the per-paste count were not sent.
    func pageAnnouncedPaste(skipped: Int, tooLarge: Int) {
        if tooLarge > 0 { setStatus(ComposerUploadError.tooLarge.localizedDescription, .warning) }
        else if skipped > 0 { setStatus("Only the first \(ComposerUploads.maxItemsPerPaste) pasted items are uploaded.", .info) }
    }

    /// One pasted file from the page (`<index>\n<name>\n<type>\n<base64>`). It is decoded off the main actor, then
    /// goes through the same paste pipeline as chat (metadata stripped, staged, uploaded with retry), and its
    /// placeholder goes in at the caret.
    func pageSentFile(_ body: String) {
        guard let uploads = self.uploads else { setStatus(ComposerUploadError.locked.localizedDescription, .warning); return }
        let target = uploadTarget, appNpub = workspace.appNpub
        Task { [weak self] in
            let decoded = await Task.detached(priority: .userInitiated) { () -> (data: Data, name: String, type: UTType)? in
                let parts = body.split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false)
                guard parts.count == 4, let data = Data(base64Encoded: String(parts[3])), data.count <= ComposerUploads.maxBytes else { return nil }
                let name = String(parts[1].prefix(255)), mime = String(parts[2].prefix(127))
                let type = UTType(mimeType: mime) ?? UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
                return (data, name, type)
            }.value
            guard let self else { return }
            guard let decoded else { self.setStatus(ComposerUploadError.unreadable.localizedDescription, .warning); return }
            let provider = NSItemProvider()
            let data = decoded.data
            provider.registerDataRepresentation(forTypeIdentifier: decoded.type.identifier, visibility: .all) { completion in
                completion(data, nil)
                return nil
            }
            if !decoded.name.isEmpty { provider.suggestedName = decoded.name }
            let tokens = uploads.paste([provider], target: target, appNpub: appNpub, context: "doc-rich")
            if !tokens.isEmpty { self.insertedTokens += tokens; self.page?.insertUploads(tokens) }
        }
    }

    // MARK: UploadTokenHost

    var uploadTarget: ChatTarget { ChatTarget(connectionId: connection.id, workspaceId: workspace.id, channelId: "content-doc-\(doc.id)") }
    var uploadText: String { ([content] + insertedTokens).joined(separator: "\n") }

    /// Puts the uploaded image or file where its placeholder is (sol `replaceDocRichUploadPlaceholder`), or removes it.
    func replaceUploadToken(_ token: String, with replacement: String) -> Bool {
        guard let page, UploadToken.contains(token: token, in: uploadText) else { return false }
        page.replaceUpload(token, node: Self.storageNode(replacement))
        insertedTokens.removeAll { $0 == token }
        return true
    }

    /// The editor node for storage Markdown from an upload (`![name](storage://id)` / `[name](storage://id)`).
    static func storageNode(_ markdown: String) -> JSONValue? {
        let pattern = try! NSRegularExpression(pattern: #"^(!?)\[([^\]\n]*)\]\(storage://([A-Fa-f0-9-]{36})\)$"#)
        let ns = markdown as NSString
        guard let m = pattern.firstMatch(in: markdown, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let id = ns.substring(with: m.range(at: 3)), name = ns.substring(with: m.range(at: 2))
        if ns.substring(with: m.range(at: 1)) == "!" {
            return .object([("type", .string("fdStorageImage")), ("attrs", .object([
                ("src", .string("storage://\(id)")), ("objectId", .string(id)), ("alt", .string(name)), ("title", .string(name))]))])
        }
        return .object([("type", .string("fdStorageFile")), ("attrs", .object([
            ("src", .string("storage://\(id)")), ("title", .string(name)), ("label", .string(name))]))])
    }
}
