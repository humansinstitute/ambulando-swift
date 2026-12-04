import AmbulandoCore
import SwiftUI

/// Explicit schema review is independent of runtime activation. It cannot imply that unsupported workflows are ready.
struct FreshCoreConnectionView: View {
    @Environment(AppModel.self) private var model
    let origin: String
    var instanceEnvelope: String? = nil
    var instanceMode: String = "https"
    @State private var flow: CoreConnectionFlow?
    @State private var workspaces: [CoreWorkspace] = []
    @State private var selected: CoreWorkspace?
    @State private var status: CoreInstallationStatus?
    @State private var review: CoreInstallationState?
    @State private var name = ""
    @State private var working = false
    @State private var message: String?
    @State private var pendingCreate = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Set up Ambulando").font(.headline)
            Text("Choose a workspace on \(origin). Your signing identity approves the app’s storage changes.").font(.caption)
            if flow == nil {
                Button(instanceEnvelope == nil ? "Find workspaces" : "Verify backend and find workspaces") { run {
                    let next: CoreConnectionFlow
                    if let instanceEnvelope { next = try await model.instanceCoreConnection(instanceEnvelope, mode: instanceMode) }
                    else { next = try await model.freshCoreConnection(origin: origin) }
                    workspaces = try await next.workspaces(); pendingCreate = try await next.pendingCreate() != nil; flow = next
                } }
            } else {
                ForEach(workspaces, id: \.id) { workspace in
                    Button(workspace.name) { run {
                        guard let flow else { return }
                        status = try await flow.select(workspace.id); selected = workspace; review = try await flow.restoreReview()
                    } }
                }
                if pendingCreate {
                    Text("A workspace creation is awaiting confirmation. Retry checks the same request.")
                    Button("Retry workspace creation") { run { guard let flow else { return }; _ = try await flow.retryCreate(); pendingCreate = false; workspaces = try await flow.workspaces() } }
                } else {
                    TextField("New workspace name", text: $name)
                    Button("Create workspace") { run {
                        guard let flow else { return }
                        do { _ = try await flow.create(name: name); workspaces = try await flow.workspaces(); name = "" }
                        catch { pendingCreate = try await flow.pendingCreate() != nil; throw error }
                    } }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if let selected {
                Text(selected.name).font(.headline)
                if let status {
                    Text(status.installed ? "Ambulando storage version \(status.version) is installed." : "Ambulando has not been installed in this workspace.")
                }
                if let review {
                    Text(review.phase == .submitted ? "Approval is awaiting confirmation." : review.phase == .installed ? "The reviewed storage changes are installed." : review.phase == .held ? "The workspace changed. Cancel this review and check again." : "Review the storage changes below before approving.")
                    Text("This approval installs Ambulando’s app tables, version history, and access rules in this workspace. Existing app data is preserved during an additive update.").font(.caption)
                    Text("\(review.review.changes.values?.count ?? 0) storage changes are included.").font(.caption)
                    DisclosureGroup("Technical details") {
                        Text(String(decoding: (try? review.review.changes.canonicalData()) ?? Data(), as: UTF8.self)).font(.caption).textSelection(.enabled)
                        Text("App: \(review.review.boundary.appNpub)\nWorkspace: \(review.review.boundary.workspaceId)\nSigner: \(review.review.boundary.signerNpub)\nManifest: \(review.review.sha256)").font(.caption).textSelection(.enabled)
                    }
                    if review.phase == .review {
                        Button(status?.installed == true ? "Approve app update" : "Approve app installation") { run {
                            guard let flow else { return }
                            do { try await flow.approve(reviewedApprovalSha256: review.review.approvalSha256) }
                            catch { self.review = try await flow.restoreReview(); throw error }
                            self.review = try await flow.restoreReview(); status = try await flow.reconcile()
                            if CoreApplicationSchema.clientRoutingEnabled { try await model.attachApprovedFreshWorkspace(flow: flow, workspace: selected) }
                        } }
                    }
                    if review.phase == .submitted {
                        Button("Check approval status") { run { guard let flow else { return }; status = try await flow.reconcile(); self.review = try await flow.restoreReview() } }
                        Button("Retry exact approval") { run { guard let flow else { return }; try await flow.retry(reviewedApprovalSha256: review.review.approvalSha256); self.review = try await flow.restoreReview(); status = try await flow.reconcile() } }
                    } else if review.phase != .installed {
                        Button("Cancel review") { run { guard let flow else { return }; try await flow.cancelReview(); self.review = nil } }
                    }
                } else if selected.ownerNpub == model.identity.npub {
                    Button(status?.installed == true ? "Review app update" : "Review app installation") { run {
                        guard let flow else { return }; _ = try await flow.review(); review = try await flow.restoreReview()
                    } }.disabled(status?.sha256 == CoreApplicationSchema.bundledSHA256)
                } else { Text("Ask the workspace owner to approve Ambulando’s storage changes.") }
                if CoreApplicationSchema.clientRoutingEnabled, status?.installed == true, status?.sha256 == CoreApplicationSchema.bundledSHA256 {
                    Button("Open app workspace") { run {
                        guard let flow else { return }
                        try await model.attachApprovedFreshWorkspace(flow: flow, workspace: selected)
                    } }
                }
                Text("Approved storage enables this app workspace after its access and schema are verified. Agent execution requires a compatible, activated Autopilot host; background push is unavailable.").font(.caption)
            }
            if working { ProgressView() }
            if let message { Text(message).foregroundStyle(.red).font(.caption) }
        }.disabled(working)
        .onDisappear { model.cancelFreshCoreConnection() }
    }
    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        working = true; message = nil
        Task { @MainActor in
            defer { working = false }
            do { try await operation() }
            catch let error as FreshCoreError {
                message = error.status == 403 ? "Only the workspace owner can approve these changes." : error.code == "required_core_capability_unavailable" ? "This backend does not yet support all features required by Ambulando." : "Setup could not finish (\(error.code)). Your saved work is preserved."
            } catch { message = error.localizedDescription }
        }
    }
}
