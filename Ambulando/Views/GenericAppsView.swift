import AmbulandoCore
import CoreFoundation
import SwiftUI

/// Personal File pins are bookmarks only. Verify every displayed title/icon from the current immutable HTML.
struct GenericAppsSection: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore
    var active = true
    var management = false
    var cards = false
    private var showsManagement: Bool {
        #if os(macOS)
        management
        #else
        true
        #endif
    }
    @Environment(\.scenePhase) private var scenePhase
    @State private var verifiedEntries: [String: Entry] = [:]
    @State private var verifiedContext: [String] = []
    @State private var pins = LiveQuery<String>(initial: "")
    @State private var apps: [Entry] = []
    @State private var adding = false
    @State private var refreshing = 0
    struct Entry: Identifiable, Sendable {
        let file: FileRecord
        let binding: GenericNappletBinding
        let code: GenericNappletCode
        var cacheKey: GenericAppDescriptorKey? { GenericAppDescriptorKey(file: file) }
        var id: String { file.id }

        /// A verified host snapshot can outlive a File listing that omits its version digest.
        /// Require the exact local immutable head and binding; never infer code from a title or pin.
        @concurrent
        nonisolated static func restoring(file: FileRecord, code: GenericNappletCode) async -> Entry? {
            guard !file.archived, ArtefactType.file(file) == .html,
                  let row = try? JSONSerialization.jsonObject(with: file.raw) as? [String: Any],
                  let head = (row["current_version_id"] as? String) ?? (row["current_version"] as? [String: Any])?["id"] as? String,
                  head.lowercased() == code.versionId.lowercased(),
                  SHA256Hex.of(Data(code.html.utf8)) == code.sha256,
                  file.sha256.map({ $0 == code.sha256 }) ?? true,
                  let metadata = row["metadata"] as? [String: Any], let htmlFlag = metadata["html_artifact"] as? NSNumber,
                  CFGetTypeID(htmlFlag) == CFBooleanGetTypeID(), htmlFlag.boolValue,
                  let bytes = try? JSONSerialization.data(withJSONObject: metadata),
                  let binding = try? GenericNappletBinding.parse(html: code.html, metadata: bytes), binding == code.binding else { return nil }
            return Entry(file: file, binding: binding, code: code)
        }
    }
    private var context: [String] { [model.connection?.id ?? "", workspace.id, String(model.wikiContextEpoch), String(model.canRead), String(refreshing),String(pins.value), String(active), String(scenePhase == .active)] }
    var body: some View {
        VStack(alignment:.leading, spacing:8) {
            if showsManagement {
                HStack {
                    Button("Add napplet", systemImage:"plus.app") { adding = true }.buttonStyle(.borderless).disabled(!model.canRead).accessibilityIdentifier("generic.add")
                    Spacer()
                    Button("Refresh", systemImage:"arrow.clockwise") { refreshing += 1 }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            #if os(macOS)
            if cards {
                MacAppGrid {
                    ForEach(apps) { app in
                        Button { model.push(.file(workspaceId: workspace.id, fileId: app.id), in: model.mode) } label: {
                            MacAppCard(title: app.binding.title, subtitle: "Personal File app", textIcon: app.binding.icon)
                        }.accessibilityIdentifier("generic.app.\(app.id)")
                    }
                }
            } else {
            ForEach(apps) { app in
                Button { model.push(.file(workspaceId:workspace.id,fileId:app.id),in:model.mode) } label: {
                    HStack { Text(app.binding.icon); Text(app.binding.title); Spacer(); Image(systemName:"chevron.right") }
                }.buttonStyle(.borderless).accessibilityIdentifier("generic.app.\(app.id)")
            }
            }
            #else
            ForEach(apps) { app in
                Button { model.push(.file(workspaceId:workspace.id,fileId:app.id),in:model.mode) } label: {
                    HStack { Text(app.binding.icon); Text(app.binding.title); Spacer(); Image(systemName:"chevron.right") }
                }.buttonStyle(.borderless).accessibilityIdentifier("generic.app.\(app.id)")
            }
            #endif
            if showsManagement {
                Text("Install an existing NStack HTML File. Apps use personal File pins; removing an app keeps its Files and history.").font(.amb(.caption)).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented:$adding, onDismiss:{ refreshing += 1 }) { AddGenericNappletView(workspace:workspace,store:store) }
        .task(id: context.prefix(4).map { $0 } + [String(active), String(scenePhase == .active)]) {
            pins.stop()
            guard active, scenePhase == .active, model.canRead else { return }
            let c = model.connection?.id ?? "", includeEpoch = cards
            pins.start(store:store,matches:{ ($0.workspaceId == workspace.id && [.pins,.access].contains($0.table)) || (includeEpoch && $0.table == .appState) }) {
                let revision = try await store.reader.genericFilePinsRevision(connectionId:c,workspaceId:workspace.id)
                #if os(macOS)
                if includeEpoch { return "\(revision):\(try await store.reader.state("local-content.epoch") ?? "")" }
                #endif
                return String(revision)
            }
        }
        .task(id:context) {
            apps = []; guard active, scenePhase == .active, let c = model.connection, let sync = model.sync, model.canRead else { return }
            var cacheContext = [c.id, c.origin, c.signerNpub, workspace.id, model.selectedWorkspaceBoundary?.id ?? "", String(model.wikiContextEpoch), String(refreshing)]
            #if os(macOS)
            if cards { cacheContext.append(pins.value) }
            #endif
            if cacheContext != verifiedContext { verifiedEntries = [:]; verifiedContext = cacheContext }
            let boundary = context
            #if os(macOS)
            if !cards { await sync.refreshPins(c, workspace) }
            #else
            await sync.refreshPins(c, workspace)
            #endif
            var verified: [Entry] = []
            var all:[PinRecord] = [], cursor = ""
            do {
                while true {
                    let page = try await store.reader.genericFilePins(connectionId:c.id,workspaceId:workspace.id,after:cursor)
                    guard !Task.isCancelled, context == boundary else { return }
                    all += page
                    guard let last = page.last else { break }; cursor = last.id
                }
            } catch { return }
            let order = Dictionary(all.sorted(by: PinRecord.displayOrder).enumerated().map { ($0.element.resourceId, $0.offset) }, uniquingKeysWith: min)
            #if os(macOS)
            // Publish all already verified local launchers before asking for any uncached File.
            // This reuses the host's encrypted, full-boundary content cache; it grants no runtime authority.
            if cards {
                for pin in all.sorted(by: PinRecord.displayOrder) {
                    guard !Task.isCancelled, context == boundary else { return }
                    guard let file = try? await store.reader.file(workspaceId: workspace.id, id: pin.resourceId) else { continue }
                    if let cached = verifiedEntries[pin.resourceId], let entry = await Entry.restoring(file: file, code: cached.code) {
                        verified.append(entry); continue
                    }
                    var local = await sync.cachedGenericNapplet(c, workspace, fileId: pin.resourceId)
                    if local == nil { local = await sync.cachedGenericNapplet(c, workspace, fileId: pin.resourceId, range: "30d") }
                    guard !Task.isCancelled, context == boundary else { return }
                    if let local, let entry = await Entry.restoring(file: file, code: local.code) {
                        verifiedEntries[pin.resourceId] = entry; verified.append(entry)
                    }
                }
                guard !Task.isCancelled, context == boundary else { return }; apps = verified.sorted { (order[$0.id] ?? Int.max) < (order[$1.id] ?? Int.max) }
                await sync.refreshPins(c, workspace)
            }
            #endif
            for pin in all.sorted(by:PinRecord.displayOrder) {
                if verified.contains(where: { $0.id == pin.resourceId }) { continue }
                guard !Task.isCancelled, context == boundary else { return }
                do {
                    let entry: Entry
                    if let cached = verifiedEntries[pin.resourceId],
                       let current = try await store.reader.file(workspaceId: workspace.id, id: pin.resourceId),
                       let key = GenericAppDescriptorKey(file: current), key == cached.cacheKey, key.matches(cached.code) {
                        entry = cached
                    } else {
                        let result = try await sync.genericAppDescriptor(c, workspace, fileId: pin.resourceId)
                        entry = Entry(file: result.file, binding: result.code.binding, code: result.code)
                    }
                    guard !Task.isCancelled, context == boundary else { return }
                    verifiedEntries[pin.resourceId] = entry
                    verified.append(entry)
                    guard !Task.isCancelled, context == boundary else { return }; apps = verified.sorted { (order[$0.id] ?? Int.max) < (order[$1.id] ?? Int.max) }
                } catch { /* Inaccessible or non-v2 pins never become trusted Apps entries. */ }
            }
            guard !Task.isCancelled, context == boundary else { return }; apps = verified.sorted { (order[$0.id] ?? Int.max) < (order[$1.id] ?? Int.max) }
        }
        .onDisappear { pins.stop() }
    }
}

struct AddGenericNappletView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let workspace: WorkspaceRecord
    let store: LocalStore
    @State private var files = LiveQuery<[FileRecord]>(initial:[])
    @State private var link = ""
    @State private var selected: String?
    @State private var candidate: FileRecord?
    @State private var code: GenericNappletCode?
    @State private var failure: String?
    @State private var loading = false
    @State private var requestedPin = false
    @State private var pins = LiveQuery<[PinnedItem]>(initial:[])
    private var context:[String] { [model.connection?.id ?? "",model.connection?.origin ?? "",model.connection?.signerNpub ?? "",model.selectedWorkspaceId ?? "",String(model.wikiContextEpoch),String(model.canRead)] }
    var body: some View {
        NavigationStack {
            Form {
                Section("Existing HTML File") {
                    Picker("Loaded Files",selection:$selected) {
                        Text("Choose a File").tag(nil as String?)
                        ForEach(files.value) { file in Text(file.displayName).tag(file.id as String?) }
                    }
                    Text("This picker shows locally loaded Files and may be incomplete. You can also paste a File link.").font(.amb(.caption))
                    TextField("File link or UUID",text:$link).textFieldStyle(.roundedBorder).accessibilityIdentifier("generic.file-link")
                    Button("Verify File") { Task { await verify() } }.disabled(loading || requestedPin).accessibilityIdentifier("generic.verify")
                }
                if let candidate, let code {
                    Section("Review app") {
                        Text("\(code.binding.icon) \(code.binding.title)")
                        Text(code.binding.capability == "private-json-file" ? "Uses an existing personal JSON File. No data is created or rebound." : "Reads authorized workspace aggregates.").font(.amb(.caption))
                        Button("Install in Apps") {
                            requestedPin = true
                            model.setPinned(true,type:.file,id:candidate.id,in:workspace)
                        }.disabled(requestedPin || !model.isUnlocked).accessibilityIdentifier("generic.install")
                        if requestedPin {
                            if let failed = model.pins.value.failure(.file,candidate.id) {
                                Text(failed.lastError ?? "Installation was not confirmed.").font(.amb(.caption)).foregroundStyle(.red)
                                Button("Review and retry") { requestedPin = false; self.candidate = nil; self.code = nil }
                            } else { Text("Waiting for NStack to confirm the File pin…").font(.amb(.caption)) }
                        }
                    }
                }
                if loading { ProgressView() }
                if let failure { Text(failure).foregroundStyle(.red) }
                if requestedPin, let notice = model.notice { Text(notice).font(.amb(.caption)) }
            }
            .navigationTitle("Add napplet")
            .toolbar { ToolbarItem(placement:.cancellationAction) { Button("Close") { dismiss() } } }
            .task {
                let c = model.connection?.id ?? ""
                files.start(store:store,matches:{ $0.workspaceId == workspace.id && $0.table == .files }) {
                    try await store.reader.files(workspaceId:workspace.id).filter { ArtefactType.file($0) == .html }
                }
                pins.start(store:store,matches:{ $0.workspaceId == workspace.id && $0.table == .pins }) {
                    try await store.reader.pinnedItems(connectionId:c,workspaceId:workspace.id)
                }
            }
            .onChange(of:pins.value) { _, pins in
                if requestedPin, let candidate, pins.contains(where:{ $0.pin.resourceType == .file && $0.pin.resourceId == candidate.id }) { dismiss() }
            }
            .onChange(of:context) { _, _ in candidate = nil; code = nil; requestedPin = false; failure = "Context changed. Verify the File again." }
            .onChange(of:link) { _, _ in candidate = nil; code = nil }
            .onChange(of:selected) { _, _ in candidate = nil; code = nil }
            .onDisappear { files.stop(); pins.stop() }
        }.frame(minWidth:320,minHeight:400)
    }
    private func verify() async {
        guard let c = model.connection, let sync = model.sync, model.canRead else { return }
        loading = true; failure = nil; candidate = nil; code = nil; defer { loading = false }
        do {
            let id: String
            if link.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, let selected { id = selected }
            else { id = try GenericNappletFileLink.parse(link, origin:c.origin, workspace:workspace.id) }
            let boundary = model.wikiContextEpoch
            let file = try await sync.genericNappletFile(c,workspace,fileId:id)
            let verified = try await sync.genericNappletCode(c,workspace,fileId:id)
            _ = try await sync.authorizeGenericNapplet(c,workspace,fileId:id,code:verified)
            guard !Task.isCancelled, boundary == model.wikiContextEpoch, model.selectedWorkspaceId == workspace.id else { return }
            candidate = file; code = verified
        } catch { failure = "This File or its declared resource could not be verified in the current workspace." }
    }
}
