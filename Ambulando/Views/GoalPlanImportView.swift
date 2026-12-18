#if os(macOS)
import AmbulandoCore
import SwiftUI
import UniformTypeIdentifiers

struct GoalPlanImportView: View {
    let goals: GoalsModel
    let workspaceID: String
    @Environment(\.dismiss) private var dismiss
    @State private var channel = ""
    @State private var filePicker = false
    @State private var fileName = ""
    @State private var data: Data?
    @State private var baseline = [GoalDocument]()
    @State private var mappings = [String: String]()
    @State private var preview: GoalPlanImport.Preview?
    @State private var error: String?
    @State private var busy = false
    @State private var confirming = false

    private var rows: [GoalDocument] {
        goals.goals.filter { $0.file.workspaceId == workspaceID && $0.file.channelId == channel && $0.storage == .relational }
            .sorted { $0.id < $1.id }
    }

    private var channels: [String] {
        Set(goals.goals.filter { $0.storage == .relational && $0.file.workspaceId == workspaceID }.map(\.file.channelId)).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import goal plan").font(.title2.bold())
            Text("Choose a channel you can edit. The server checks access when you apply. Only channels with relational goals are listed.")
            Picker("Channel", selection: $channel) {
                Text("Choose channel").tag("")
                ForEach(channels, id: \.self) { id in
                    let example = goals.goals.first { $0.file.channelId == id }?.goal.name ?? ""
                    Text("\(id == goals.channel?.id ? "Personal Goals" : example) · \(id)").tag(id)
                }
            }
            .onChange(of: channel) { mappings = [:]; review() }
            HStack {
                Button("Choose plan JSON…") { filePicker = true }.disabled(rows.isEmpty)
                Text(fileName).lineLimit(1)
                Spacer()
                Button("Refresh and review") {
                    busy = true
                    Task { await goals.refresh(); mappings = [:]; review() }
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
            if let preview {
                if baseline != rows { Text("Goals changed. Refresh and review again.").foregroundStyle(.orange) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(preview.choices, id: \.sourceId) { choice in
                            Text(choice.name).font(.headline)
                            Picker("Destination", selection: Binding(get: { mappings[choice.sourceId] ?? choice.suggested }, set: {
                                mappings[choice.sourceId] = $0.isEmpty ? nil : $0
                                review()
                            })) {
                                if choice.suggested.isEmpty { Text("Choose match").tag("") }
                                ForEach(choice.options.keys.sorted(), id: \.self) { key in
                                    Text(choice.options[key] ?? key).tag(key)
                                }
                            }
                        }
                        ForEach(preview.issues.indices, id: \.self) { Text(preview.issues[$0]).foregroundStyle(.orange) }
                        ForEach(preview.lines.indices, id: \.self) { Text(preview.lines[$0]) }
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
            }
            Spacer()
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Close") { dismiss() }
                Button("Apply reviewed changes…") { confirming = true }
                    .disabled(preview?.canApply != true || baseline != rows || rows.isEmpty)
            }
        }
        .padding(20).frame(width: 680, height: 550).disabled(busy).interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $filePicker, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            busy = true
            preview = nil
            data = nil
            fileName = url.lastPathComponent
            mappings = [:]
            Task {
                do {
                    data = try await Task.detached {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        let file = try FileHandle(forReadingFrom: url)
                        defer { try? file.close() }
                        return try file.read(upToCount: 1_048_577) ?? Data()
                    }.value
                    review()
                } catch { self.error = "Could not open this plan."; busy = false }
            }
        }
        .confirmationDialog("Save changes to \(preview?.edits.count ?? 0) goals in \(channel)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Apply changes") { apply() }
        }
    }

    private func review() {
        preview = nil
        error = nil
        baseline = rows
        guard let data, !baseline.isEmpty else { busy = false; return }
        busy = true
        Task {
            defer { busy = false }
            do {
                preview = try await Task.detached { [baseline, workspaceID, channel, mappings] in
                    try GoalPlanImport.preview(data: data, baseline: baseline, workspaceId: workspaceID,
                                               channelId: channel, mappings: mappings)
                }.value
            } catch { self.error = GoalsModel.message(error) }
        }
    }

    private func apply() {
        guard let preview, preview.canApply, !busy, !rows.isEmpty, rows == baseline else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await goals.saveTree(preview.edits, baseline: baseline, channel: channel, requireFullBaseline: true)
                dismiss()
            } catch { self.error = GoalsModel.message(error); self.preview = nil }
        }
    }
}
#endif
