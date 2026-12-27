import AmbulandoCore
import SwiftUI

/// Manage Workspace > NStack Schema: every schema version applied to this workspace's NStack and the reviewed updates waiting for
/// approval. Opening it reads only; one tap on Approve stages over the exact installed base, verifies the checksum, approves and reads back.
struct NStackSchemaView: View {
    @Environment(AppModel.self) private var model
    #if os(macOS)
    @Environment(MacUI.self) private var ui: MacUI?
    #endif
    @State private var load: NStackSchemaLoad?
    @State private var approving: String?
    @State private var failure: String?
    @State private var attempt = 0

    var body: some View {
        let target = model.nstackSchemaTarget()
        List {
            Section {
                Text("Schemas describe the data Ambulando keeps in this workspace's NStack. Updates are additive, reviewed in this build, and approved here by the workspace owner or a manager. Until one is approved everything keeps working as it does now.")
                    .font(.amb(.footnote)).foregroundStyle(.secondary)
                Button("Check again") { attempt += 1 }.accessibilityIdentifier("nstack.schema.refresh")
            }
            if let failure {
                Section { Text(failure).font(.amb(.footnote)).foregroundStyle(Amb.warning).accessibilityIdentifier("nstack.schema.failure") }
            }
            switch load {
            case nil:
                Section { ProgressView("Checking this workspace…").accessibilityIdentifier("nstack.schema.loading") }
            case .unavailable(let code)?:
                problem("The installed schema could not be read right now.", code: code)
            case .loaded(let snapshot)?:
                content(snapshot, target: target)
            }
        }
        .navigationTitle("NStack Schema")
        .accessibilityIdentifier("nstack.schema")
        .task(id: "\(model.selectedWorkspaceBoundary?.id ?? "")|\(model.isUnlocked)|\(attempt)") {
            guard let target = model.nstackSchemaTarget() else { load = .unavailable(code: "locked_or_no_workspace"); return }
            load = nil
            if let result = await model.loadNStackSchema(target) { load = result }
        }
    }

    @ViewBuilder private func content(_ snapshot: NStackSchemaSnapshot, target: NStackSchemaTarget?) -> some View {
        if let p = snapshot.problem {
            problem(p.message, code: p.reasonCode, installed: snapshot.installed)
        }
        let awaiting = snapshot.awaiting
        Section("Waiting for approval") {
            if awaiting.isEmpty {
                Text(snapshot.problem == nil ? "No new schemas are waiting. This workspace is up to date with this build." : "Nothing can be offered until the installed schema is known.")
                    .font(.amb(.footnote)).foregroundStyle(.secondary).accessibilityIdentifier("nstack.schema.none")
            }
            ForEach(awaiting) { entry in pendingRow(entry, snapshot: snapshot, target: target) }
        }
        Section("Applied versions") {
            ForEach(snapshot.entries) { entry in
                if entry.status == .applied {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(entry.title).font(.amb(.subheadline).weight(.semibold))
                            Spacer()
                            Label("Approved", systemImage: "checkmark.seal").font(.amb(.caption)).foregroundStyle(.secondary)
                        }
                        Text("Version \(entry.version) · checksum \(entry.sha256)").font(.system(.caption2, design: .monospaced)).foregroundStyle(Amb.mutedForeground).textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("nstack.schema.applied.\(entry.version)")
                }
            }
            if snapshot.applied.isEmpty { Text("No applied version could be confirmed.").font(.amb(.footnote)).foregroundStyle(.secondary) }
            Text("The workspace server does not list its manifest history to apps, so this shows the installed version and the versions this build knows lead to it.")
                .font(.amb(.caption)).foregroundStyle(.secondary)
        }
    }

    private func problem(_ message: String, code: String, installed: TypedInboxInstallBase? = nil) -> some View {
        Section {
            Text(message).font(.amb(.footnote)).foregroundStyle(Amb.warning)
            Text("Reason: \(code)").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
            if let installed { Text("Installed: version \(installed.version) \(installed.sha256 ?? "")").font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled) }
            Button("Retry") { attempt += 1 }.accessibilityIdentifier("nstack.schema.retry")
        }
        .accessibilityIdentifier("nstack.schema.problem")
    }

    @ViewBuilder private func pendingRow(_ entry: NStackSchemaEntry, snapshot: NStackSchemaSnapshot, target: NStackSchemaTarget?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(entry.title).font(.amb(.subheadline).weight(.semibold))
            if entry.kind == .stepData {
                Text("Save structured results for steps that request them. Existing Routines can continue without this update. Approval adds storage only and leaves earlier runs unchanged.").font(.amb(.footnote))
            }
            if let summary = entry.summary { SchemaSummary(summary: summary) }
            switch entry.status {
            case .pending:
                if snapshot.canApprove, let target {
                    Button(approving == entry.id ? "Approving…" : "Approve version \(entry.version)") {
                        approving = entry.id; failure = nil
                        Task { @MainActor in
                            let message = await model.approveNStackSchema(target, entry: entry)
                            approving = nil
                            if let message { failure = message }
                            else {
                                #if os(macOS)
                                ui?.agentDefinitions.requestRefresh(workspaceId: target.boundary.workspaceId)
                                await MacRoutineExecution.receiver.notifyEligibilityChanged(boundary: target.boundary)
                                #endif
                            }
                            attempt += 1
                        }
                    }
                    .disabled(approving != nil)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("nstack.schema.approve.\(entry.version)")
                } else {
                    Text("The workspace owner must review this update.").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                        .accessibilityIdentifier("nstack.schema.owner-must-review.\(entry.version)")
                }
            case .waiting(let version):
                Text("Approve version \(version) first; this update builds on it.").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
            default: EmptyView()
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nstack.schema.pending.\(entry.version)")
    }
}

/// What a reviewed update adds, keeps and permits, with its full checksum. Built only from the bundled profile.
struct SchemaSummary: View {
    let summary: TypedInboxReviewSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if summary.version == 12 {
                Text("Permanently enables history for future Quick Data values and responses. Previously overwritten data cannot be recovered by this update. Update older clients before approving or they may stop syncing.").font(.amb(.footnote))
                Text("Base checksum \(summary.baseSha256)").font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
            } else if summary.version == 9 {
                Text("Adds permanent storage for remote agent proposals and decisions. This update grants no folder access and approves no agents. Older clients may pause sync.").font(.amb(.footnote))
                Text("Base checksum \(summary.baseSha256)").font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
            } else if summary.version == 6 {
                Text("Permanent storage update only. Older clients may pause sync. Confirm server support before approving. This does not enable execution.").font(.amb(.footnote))
                Text("Base checksum \(summary.baseSha256)").font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
            } else {
                Text("One-time, permanent and additive: existing data and other clients keep working, and it cannot be undone.").font(.amb(.footnote))
            }
            block("Adds \(summary.addedTables.count) tables", summary.addedTables)
            block(summary.version == 12 ? "Retains tables" : "Keeps unchanged", summary.preservedTables)
            block("Permits", ([6, 9, 12].contains(summary.version) ? [] : [
                "You: " + summary.ownerPermissions.joined(separator: ", "),
                "Your Chief of Staff: " + summary.chiefOfStaffPermissions.joined(separator: ", "),
            ]) + summary.verbs.sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value)" })
            Text("Version \(summary.version) over installed version \(summary.baseVersion)").font(.amb(.caption).weight(.semibold))
            Text("Checksum \(summary.sha256)").font(.system(.caption2, design: .monospaced)).foregroundStyle(Amb.mutedForeground).textSelection(.enabled)
        }
    }

    private func block(_ title: String, _ lines: [String]) -> some View {
        DisclosureGroup(title) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(lines, id: \.self) { Text($0).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground).textSelection(.enabled) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.font(.amb(.footnote).weight(.semibold))
    }
}

/// The on-load notice for the owner or a manager when this build has a reviewed schema waiting. It runs in the background after the app is
/// usable, never blocks anything, and quiets for a day after "Remind me later" or opening the screen.
struct NStackSchemaNotice: ViewModifier {
    @Environment(AppModel.self) private var model
    private enum Route: String, Identifiable { case notice, manage; var id: String { rawValue } }
    @State private var route: Route?
    @State private var pending: [NStackSchemaEntry] = []

    func body(content: Content) -> some View {
        content
            .task(id: "\(model.selectedWorkspaceBoundary?.id ?? "")|\(model.isUnlocked)") { await check() }
            .sheet(item: $route) { route in
                switch route {
                case .notice: notice
                case .manage:
                    if let workspace = model.selectedWorkspace, let connection = model.connection {
                        WorkspaceManagementView(workspace: workspace, connection: connection, initialSection: .nstackSchema)
                            .id("\(connection.id):\(workspace.id):schema")
                    }
                }
            }
    }

    private func check() async {
        guard let target = model.nstackSchemaTarget() else { return }
        // Let the first screen and its local data settle; nothing here is on the path to opening the app.
        try? await Task.sleep(for: .seconds(3))
        guard !Task.isCancelled, model.nstackSchemaTarget()?.boundary == target.boundary else { return }
        guard case .loaded(let snapshot)? = await model.loadNStackSchema(target), snapshot.canApprove, !snapshot.pending.isEmpty, !snapshot.pending.contains(where: { $0.kind == .quickHistory }),
              await model.nstackSchemaShouldPrompt(target, pending: snapshot.pending), route == nil else { return }
        pending = snapshot.pending
        route = .notice
    }

    private var notice: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("A new schema is available").font(.amb(.title3).weight(.bold)).accessibilityIdentifier("nstack.schema.notice.title")
            Text("This workspace's NStack can take an update that Ambulando needs for new features. Nothing changes until you approve it, and everything keeps working as it does now.")
                .font(.amb(.subheadline))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(pending) { entry in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(entry.title).font(.amb(.subheadline).weight(.semibold))
            if entry.kind == .stepData {
                Text("Save structured results for steps that request them. Existing Routines can continue without this update. Approval adds storage only and leaves earlier runs unchanged.").font(.amb(.footnote))
            }
                            if let summary = entry.summary { SchemaSummary(summary: summary) }
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Remind me later") { snooze(then: nil) }.keyboardShortcut(.cancelAction).accessibilityIdentifier("nstack.schema.notice.later")
                Button("Review in NStack Schema") { snooze(then: .manage) }.buttonStyle(.borderedProminent).accessibilityIdentifier("nstack.schema.notice.review")
            }
        }
        .padding(20)
        .frame(minWidth: 460, idealWidth: 540, minHeight: 360)
    }

    private func snooze(then next: Route?) {
        let entries = pending
        if let target = model.nstackSchemaTarget() { Task { await model.nstackSchemaSnooze(target, pending: entries) } }
        route = next
    }
}

extension View {
    func nstackSchemaNotice() -> some View { modifier(NStackSchemaNotice()) }
}
