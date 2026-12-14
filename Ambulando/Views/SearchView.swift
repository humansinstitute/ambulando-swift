import AmbulandoCore
import SwiftUI

/// Search over what is stored on this iPhone (SQLite full-text index); nothing is sent to Tower.
struct SearchView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let workspace: WorkspaceRecord
    let store: LocalStore
    @State private var query = ""
    @State private var hits: [SearchHit] = []
    @State private var searched = ""
    @State private var generation = 0
    @State private var artefactType: ArtefactType?
    @State private var currentChannelOnly = false
    private var visibleHits: [SearchHit] {
        hits.filter { hit in
            (!currentChannelOnly || hit.channelId == model.context.channelId) &&
            (artefactType == nil || (artefactType == .document ? hit.kind == .doc : hit.artefactType == artefactType))
        }
    }

    var body: some View {
        let path = Binding(get: { model.searchPath ?? [] }, set: { model.searchPath = $0 })
        NavigationStack(path: path) {
            List {
                ForEach(groups, id: \.0) { title, rows in
                    Section(title) {
                        ForEach(rows) { hit in
                            if let route = route(hit) {
                                Button {
                                    if hit.kind == .message, let channel = hit.channelId, let connection = model.connection {
                                        let target = ChatTarget(connectionId: connection.id, workspaceId: workspace.id,
                                                                channelId: channel, threadId: hit.threadId)
                                        ReadingPositions.shared.record(target, firstVisible: hit.recordId)
                                    }
                                    model.followLink(route)
                                } label: {
                                    row(hit).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("search.hit")
                            } else {
                                row(hit)
                            }
                        }
                    }
                }
            }
            .groupedList()
            .scrollContentBackground(.hidden)
            .background(Amb.canvas)   // grouped rows (white) on the recessed surface
            .overlay {
                if visibleHits.isEmpty {
                    EmptyNote(title: searched.count >= 2 ? "No matches" : "Search this \(Device.name)",
                              systemImage: "magnifyingglass",
                              detail: "Searches messages, tasks, documents and files saved on this \(Device.name) for the current workspace.")
                }
            }
            .searchable(text: $query, placement: .drawerAlways, prompt: "Messages, tasks, docs, files")
            .safeAreaInset(edge: .top, spacing: 0) {
                ListHeaderBar {
                    Picker("Artefact type", selection: $artefactType) {
                        Text("All records").tag(Optional<ArtefactType>.none)
                        ForEach(ArtefactType.allCases) { Text($0.label).tag(Optional($0)) }
                    }
                    if model.context.channelId != nil { Toggle("This channel", isOn: $currentChannelOnly) }
                }
            }
            .navigationTitle("Search")
            .inlineTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .navigationDestination(for: WorkRoute.self) { WorkDestination(route: $0) }
        }
        #if os(macOS)
        .background(MacBackMonitor(model: model))
        #endif
        .onAppear { model.searchPath = [] }
        .onDisappear { model.searchPath = nil }
        .environment(\.openMention, OpenMentionAction { model.openRecord(kind: $0, id: $1) })
        .environment(\.pushRoute, PushRouteAction { model.followLink($0) })
        .task(id: query) { await run() }
    }

    private var groups: [(String, [SearchHit])] {
        let order: [(SearchHit.Kind, String)] = [(.task, "Tasks"), (.doc, "Documents"), (.file, "Files"), (.message, "Messages")]
        return order.compactMap { kind, title in
            let rows = visibleHits.filter { $0.kind == kind }
            return rows.isEmpty ? nil : (title, rows)
        }
    }

    private func place(_ hit: SearchHit) -> String? {
        let nav = model.navigation.value
        guard let channel = nav.channel(hit.channelId) else { return nil }
        return [nav.scope(channel.scopeId)?.name, "#" + nav.label(channel)].compactMap { $0 }.joined(separator: " · ")
    }

    private func row(_ hit: SearchHit) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(hit.title).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground).lineLimit(1)
            if !hit.snippet.isEmpty { Text(hit.snippet).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).lineLimit(2) }
            // Search spans the workspace; each result says where it lives, without changing the source context.
            if let place = place(hit) { Text(place).font(.amb(.caption2).weight(.semibold)).foregroundStyle(Amb.primaryText).lineLimit(1) }
        }
    }

    private func route(_ hit: SearchHit) -> WorkRoute? {
        switch hit.kind {
        case .task: .task(workspaceId: workspace.id, taskId: hit.recordId)
        case .doc: .doc(workspaceId: workspace.id, docId: hit.recordId)
        case .file: .file(workspaceId: workspace.id, fileId: hit.recordId)
        case .message:
            if let channel = hit.channelId, let thread = hit.threadId { .thread(workspaceId: workspace.id, channelId: channel, threadId: thread) }
            else { hit.channelId.map { .channel(workspaceId: workspace.id, channelId: $0) } }
        }
    }

    /// Debounced; a slower earlier query never replaces a newer one.
    private func run() async {
        generation += 1
        let current = generation, text = query, store = store, w = workspace.id
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        let found = (try? await store.reader.search(workspaceId: w, text: text)) ?? []
        guard !Task.isCancelled, current == generation, query == text else { return }
        hits = found
        searched = text
    }
}
