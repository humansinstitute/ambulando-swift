#if os(macOS)
import AmbulandoCore
import SwiftUI
import UniformTypeIdentifiers

struct GoalPlanImportView: View {
    let goals: GoalsModel
    let workspaceID: String
    let selectedGoalID: String?
    let matchingGoals: [GoalDocument]
    let filtered: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var channel = ""
    @State private var filePicker = false
    @State private var fileName = ""
    @State private var data: Data?
    private struct Destination: Decodable, Sendable {
        let schema: String
        let workspace, channel: String?
    }
    @State private var isUpdate = false
    @State private var baseline = [GoalDocument]()
    @State private var changes: GoalPlanChanges.Preview?
    @State private var preview: GoalPlanImport.Preview?
    @State private var error: String?
    @State private var busy = false
    @State private var choosingChannel = false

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
            if !channel.isEmpty && !channels.contains(channel) {
                Text("The destination is no longer available. Reopen Import plan.")
            } else if channels.isEmpty {
                Text("Open a channel with relational goals before importing.")
            } else if choosingChannel {
                if selectedGoalID != nil {
                    Text("The selected goal is unavailable for import. Choose another channel for the whole plan.")
                }
                Picker("Channel", selection: $channel) {
                    Text("Choose a channel you can edit").tag("")
                    ForEach(channels, id: \.self) { id in Text(label(id)).tag(id) }
                }
            } else {
                Text("Destination · \(label(channel))")
            }
            HStack {
                Button("Choose plan or changes JSON…") { filePicker = true }.disabled(channels.isEmpty)
                Text(fileName).lineLimit(1)
            }
            if let error {
                Text(error).foregroundStyle(.red)
                if data != nil {
                    Button("Refresh and review") {
                        busy = true
                        Task { await goals.refresh(); review() }
                    }
                }
            }
            if baseline != rows && (preview != nil || changes != nil) {
                Text("Goals changed. Review the updated summary before importing.").foregroundStyle(.orange)
                Button("Update summary") { review() }
            } else if let changes {
                Text(changes.summary).font(.headline)
                Text("\(changes.edits.count) goals to update · \(changes.skipped) already applied")
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(changes.changes.enumerated()), id: \.offset) { _, line in
                            Text(verbatim: line).fixedSize(horizontal: false, vertical: true)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if let preview {
                Text(preview.canApply
                     ? "\(preview.edits.count) new goals · \(preview.dependencies) dependencies · \(preview.deliverables) deliverables · \(preview.underway) underway · \(preview.skipped) already imported"
                     : "All \(preview.skipped) goals were already imported. No changes needed.")
            }
            Text(changes != nil ? "Apply changes saves all edits together. Linked goals also receive revision updates to check for conflicts." : "Existing goals and checkpoints stay unchanged. The server checks write access on import.")
                .foregroundStyle(.secondary)
            Spacer()
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Close") { dismiss() }
                Button(changes == nil ? "Import" : "Apply changes") { apply() }
                    .disabled(error != nil || (preview?.canApply != true && changes?.canApply != true) || baseline != rows || rows.isEmpty)
            }
        }
        .padding(20).frame(width: 540, height: changes == nil ? 360 : 560).disabled(busy).interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $filePicker, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            busy = true
            preview = nil
            changes = nil
            data = nil
            fileName = url.lastPathComponent
            Task {
                do {
                    let (bytes, destination) = try await Task.detached {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        let file = try FileHandle(forReadingFrom: url)
                        defer { try? file.close() }
                        let bytes = try file.read(upToCount: 1_048_577) ?? Data()
                        return (bytes, try? JSONDecoder().decode(Destination.self, from: bytes))
                    }.value
                    data = bytes
                    isUpdate = destination?.schema == "ambulando.goal-edits.v1"
                    if isUpdate {
                        guard destination?.workspace == workspaceID,
                              let destination = destination?.channel, channels.contains(destination) else {
                            error = "These changes belong to a different workspace or unavailable channel."
                            self.data = nil
                            busy = false
                            return
                        }
                        if destination != channel { channel = destination; return }
                    }
                    review()
                } catch { self.error = "Could not open this plan."; busy = false }
            }
        }
        .onAppear {
            // A background refresh must never redirect an open import.
            guard channel.isEmpty else { return }
            if let automaticChannel { channel = automaticChannel }
            else { choosingChannel = true }
        }
        .onChange(of: channel) { review() }
    }

    private var automaticChannel: String? {
        Self.destination(selected: selectedGoalID, matching: matchingGoals, filtered: filtered,
                         workspace: workspaceID, channels: channels, personal: goals.allAccessible ? nil : goals.channel?.id)
    }

    // A highlighted fallback row is not an explicit choice of import destination.
    static func destination(selected: String?, matching: [GoalDocument], filtered: Bool,
                            workspace: String, channels: [String], personal: String?) -> String? {
        if let selected {
            guard let doc = matching.first(where: { $0.id == selected }), doc.storage == .relational,
                  doc.file.workspaceId == workspace, channels.contains(doc.file.channelId) else { return nil }
            return doc.file.channelId
        }
        guard !filtered else { return nil }
        if let personal { return channels.contains(personal) ? personal : nil }
        return channels.count == 1 ? channels.first : nil
    }

    private func label(_ id: String) -> String {
        if id == goals.channel?.id { return "Personal Goals" }
        let example = goals.goals.first { $0.file.channelId == id }?.goal.name ?? ""
        return "\(example) · \(id)"
    }

    private func review() {
        preview = nil
        changes = nil
        error = nil
        baseline = rows
        guard let data, !baseline.isEmpty else { busy = false; return }
        busy = true
        Task { [baseline, workspaceID, channel] in
            defer { busy = false }
            do {
                if isUpdate {
                    changes = try await Task.detached {
                        try GoalPlanChanges.preview(data: data, baseline: baseline, workspaceId: workspaceID, channelId: channel)
                    }.value
                    return
                }
                preview = try await Task.detached {
                    try GoalPlanImport.preview(data: data, baseline: baseline, workspaceId: workspaceID,
                                               channelId: channel)
                }.value
            } catch {
                self.error = GoalsModel.message(error)
            }
        }
    }

    private func apply() {
        guard let edits = changes?.edits ?? preview?.edits, !edits.isEmpty, !busy, !rows.isEmpty, rows == baseline else { return }
        busy = true
        Task { [baseline, channel] in
            defer { busy = false }
            do {
                if changes != nil, let data {
                    try await goals.saveTree(edits, baseline: baseline, channel: channel, reviewedChanges: data)
                } else {
                    try await goals.saveTree(edits, baseline: baseline, channel: channel, requireFullBaseline: true)
                }
                dismiss()
            } catch { self.error = GoalsModel.message(error) }
        }
    }
}
#endif
