import AmbulandoCore
import SwiftUI

/// Where a typed workspace stands for the Chief of Staff topic index tables, and the owner's one-time review of the update that adds them.
/// The settings row ALWAYS shows a state (checking, needs approval, approved, or why it cannot be checked with a Retry); it is never
/// absent. The loading task hangs on a view that always renders: a task on a view that is empty until the state loads never starts.
/// The owner sees "Review the topic index update"; everyone else is told the owner must review it. Nothing here changes any data:
/// opening or cancelling the review contacts Tower only for a read-only check.
struct ChiefOfStaffTablesStatusRow: View {
    @Environment(AppModel.self) private var model
    @State private var state: TypedChiefOfStaffState?
    @State private var reviewOpen = false
    @State private var attempt = 0
    /// Shown in the Inbox when the Inbox is already working, to keep it out of the way until the owner can act on it.
    var onlyWhenActionable = false

    private var row: TypedChiefOfStaffRow {
        let target = model.chiefOfStaffTablesTarget()
        let failure = model.selectedWorkspaceBoundary.flatMap { boundary in model.workspaceEntries.first { $0.boundary == boundary }?.runtime?.typedInboxFailure }
        return TypedChiefOfStaffRow.make(typed: target != nil, typedFailure: failure, state: state, viewerIsOwner: target?.viewerIsOwner ?? false)
    }

    var body: some View {
        let row = row
        VStack(alignment: .leading, spacing: 4) {
            if !onlyWhenActionable {
                settingsRow(row)
            } else if row.offersReview {
                banner(row)
            } else {
                Color.clear.frame(height: 0)   // keeps the loading task alive in the Inbox, where the banner is hidden until there is something to act on
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Always-present content: the check must run whatever the result, and again after unlock, a workspace change or Retry.
        .task(id: "\(model.selectedWorkspaceBoundary?.id ?? "")|\(model.isUnlocked)|\(model.chiefOfStaffTablesTarget() != nil)|\(attempt)") {
            guard let target = model.chiefOfStaffTablesTarget() else { state = nil; return }
            state = nil
            let result = await model.refreshChiefOfStaffTablesState(target)
            guard !Task.isCancelled else { return }
            state = result ?? .unavailable("check_interrupted")
        }
        .sheet(isPresented: $reviewOpen) {
            if let target = model.chiefOfStaffTablesTarget() {
                ChiefOfStaffTablesReviewSheet(target: target) { attempt += 1 }
            }
        }
    }

    @ViewBuilder private func settingsRow(_ row: TypedChiefOfStaffRow) -> some View {
        HStack(spacing: 8) {
            if row.kind == .checking { ProgressView().controlSize(.small) }
            Text(row.message)
                .font(.amb(row.kind == .approved ? .caption : .footnote))
                .foregroundStyle(row.kind == .unavailable || row.kind == .unsupported ? Amb.warning : Amb.mutedForeground)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("cos.tables.status")
            if row.offersReview {
                Button("Review the topic index update") { reviewOpen = true }
                    .font(.amb(.footnote).weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(Amb.primaryText)
                    .accessibilityIdentifier("cos.tables.review")
            } else if row.canRetry {
                Button("Retry") { attempt += 1 }
                    .font(.amb(.footnote).weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(Amb.primaryText)
                    .accessibilityIdentifier("cos.tables.retry")
            }
        }
        if let code = row.reasonCode {
            Text("Reason: \(code)").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).textSelection(.enabled)
                .accessibilityIdentifier("cos.tables.reason")
        }
    }

    /// The Personal Inbox shows only an owner-actionable banner, like the Inbox update's.
    private func banner(_ row: TypedChiefOfStaffRow) -> some View {
        HStack(spacing: 8) {
            Text(row.message)
                .font(.amb(.footnote))
                .foregroundStyle(Amb.warning)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("cos.tables.notice")
            Button("Review the topic index update") { reviewOpen = true }
                .font(.amb(.footnote).weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(Amb.primaryText)
                .accessibilityIdentifier("cos.tables.review")
        }
        .padding(10)
        .background(Amb.warningBackground, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cos.tables.banner")
    }
}

/// The owner's review of the topic index update: exactly what the reviewed manifest adds, keeps and permits, with its full checksum.
/// Opening or cancelling this sheet changes nothing; one tap on the confirming button runs stage (over Inbox version 3 only), checksum
/// comparison, approval and read-back. Tower decides whether this account may approve (`workspace.manage`).
private struct ChiefOfStaffTablesReviewSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let target: ChiefOfStaffTablesTarget
    let finished: () -> Void
    @State private var offer: TypedChiefOfStaffOffer?
    @State private var approving = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review the topic index update")
                .font(.amb(.title3).weight(.bold))
                .accessibilityIdentifier("cos.review.title")
            switch offer {
            case nil:
                ProgressView("Checking this workspace…").accessibilityIdentifier("cos.review.loading")
            case .nothing(let message)?:
                Text(message).font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground).accessibilityIdentifier("cos.review.nothing")
            case .offer(let profile, let summary)?:
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("This one-time, permanent update lets the workspace keep your Chief of Staff topic index in Ambulando App Data tables instead of one file with a 4 MiB limit. It is additive: existing data and other clients keep working, and it cannot be undone. Approving it does not move the index; an operator switches that over separately, and until then your index is read exactly as it is now.")
                            .font(.amb(.subheadline))
                        section("Adds \(summary.addedTables.count) tables", summary.addedTables)
                        section("Keeps unchanged", summary.preservedTables)
                        section("Who can read the index", [
                            "Private: you and your Chief of Staff. Nobody else has any access.",
                            "You: " + summary.ownerPermissions.joined(separator: ", "),
                            "Your Chief of Staff: " + summary.chiefOfStaffPermissions.joined(separator: ", "),
                            "Not encrypted: the workspace server can read the index, as it can the file today.",
                        ])
                        section("Table permissions", summary.verbs.sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value)" })
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Version \(summary.version) over installed version \(summary.baseVersion)").font(.amb(.footnote).weight(.semibold))
                            Text("Checksum").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                            Text(summary.sha256).font(.system(.footnote, design: .monospaced)).textSelection(.enabled).accessibilityIdentifier("cos.review.checksum")
                            Text("Installed base (Inbox) \(summary.baseSha256)").font(.system(.caption2, design: .monospaced)).foregroundStyle(Amb.mutedForeground).textSelection(.enabled)
                        }
                    }
                }
                if let failure { Text(failure).font(.amb(.footnote)).foregroundStyle(Amb.warning).accessibilityIdentifier("cos.review.failure") }
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss(); finished() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(approving)
                        .accessibilityIdentifier("cos.review.cancel")
                    Button(approving ? "Approving…" : "Approve version \(summary.version)") {
                        approving = true
                        Task { @MainActor in
                            let message = await model.approveChiefOfStaffTables(target, profile: profile)
                            approving = false
                            if let message { failure = message } else { dismiss(); finished() }
                        }
                    }
                    .disabled(approving)
                    .accessibilityIdentifier("cos.review.approve")
                }
            }
            if case .nothing? = offer {
                HStack { Spacer(); Button("Close") { dismiss(); finished() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("cos.review.close") }
            }
        }
        .padding(20)
        .frame(minWidth: 460, idealWidth: 520, minHeight: 360)
        .task { offer = await model.chiefOfStaffTablesOffer(target) }
    }

    private func section(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.amb(.footnote).weight(.semibold))
            ForEach(lines, id: \.self) { Text($0).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground).textSelection(.enabled) }
        }
    }
}
