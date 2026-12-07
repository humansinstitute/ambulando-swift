import AmbulandoCore
import SwiftUI

private struct PersonalInboxViewSnapshot: Sendable, Equatable {
    var binding: PersonalInboxBinding?
    var active: [PersonalInboxCard] = []
    var agents: [PersonalInboxAgentOption] = []
    /// The assigned CoS has a verified roster enrolled in this Inbox channel (see `PersonalInboxProtocol.isRuntimeConnected`).
    var runtimeConnected = false
}

/// Local-first Personal Inbox screen. Renders persisted partitioned SQLite captures/proposals immediately:
/// - Active stack strictly oldest-capture-first (FIFO), new captures join bottom, no age cutoff.
/// - Original capture and numbered next-step options dominate; agent commentary is secondary.
/// - Option 1 is the recommendation; prepared details are inspectable; tapping an option
///   human-signs and submits immediately without a second confirmation dialog.
/// - Chat icon hands off to a new contextual thread in the viewer's canonical CoS DM.
struct PersonalInboxView: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore

    @State private var query = LiveQuery<PersonalInboxViewSnapshot>(initial: PersonalInboxViewSnapshot())
    /// Processed history can grow without bound, so it is read only while its tab is shown.
    @State private var processedQuery = LiveQuery<[PersonalInboxCard]>(initial: [])
    @State private var tab: InboxTab = .active
    @State private var searchText = ""
    @State private var captureOpen = false
    @State private var assignOpen = false
    @State private var agentSetupOpen = false
    @State private var statusNotice: String?
    /// The workspace runtime this screen was opened for; every action writes there, never to a later selection.
    @State private var target: PersonalInboxTarget?

    enum InboxTab: String, CaseIterable {
        case active, processed
    }

    private var snap: PersonalInboxViewSnapshot { query.value }

    private var cosDisplayName: String {
        snap.binding?.assignedCosDisplayName ?? "Chief of Staff"
    }

    private var filteredProcessed: [PersonalInboxCard] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return processedQuery.value }
        return processedQuery.value.filter { c in
            c.sourceBody.lowercased().contains(needle) ||
                (c.proposal?.interpretation.lowercased().contains(needle) == true) ||
                (c.selection?.selectedOutgoingBody?.lowercased().contains(needle) == true) ||
                (c.handoff?.destinationLabel.lowercased().contains(needle) == true) ||
                (c.selection?.optionKey.lowercased().contains(needle) == true)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let notice = statusNotice {
                noticeBanner(notice)
            } else if let background = model.syncError(forKey: PersonalInboxSender.key) {
                noticeBanner(background)
            }
            if target == nil {
                unavailableBanner
            } else {
                cosBanner
            }
            if tab == .processed {
                processedSearchBar
            }
            Divider()
            contentBody
        }
        .background(Amb.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inbox.screen")
        .task(id: workspace.id) {
            let workspaceId = workspace.id
            target = model.personalInboxTarget(workspaceId: workspaceId)
            let keys = try? target.map { try PersonalInboxKeys(boundary: $0.boundary) }
            query.start(store: store, matches: { key in
                (key.workspaceId == nil || key.workspaceId == workspaceId) &&
                    // Capture bodies arrive with their Inbox rows (`.personalInbox`); unrelated workspace messages do not rerun this.
                    [.personalInbox, .members, .access, .agents].contains(key.table)
            }) {
                let directory = try await store.reader.directoryMembers(workspaceId: workspaceId)
                let memberNpubs = Dictionary(
                    directory.compactMap { member -> (String, String)? in
                        guard !member.actorId.isEmpty else { return nil }
                        return (member.actorId, member.npub)
                    },
                    uniquingKeysWith: { first, _ in first }
                )
                let agents = directory.filter { $0.kind == "agent" }.map {
                    PersonalInboxAgentOption(
                        actorId: $0.actorId,
                        npub: $0.npub,
                        displayName: PersonNamePolicy.usable($0.displayName) ?? String($0.npub.prefix(16))
                    )
                }
                guard let keys else { return PersonalInboxViewSnapshot(agents: agents) }
                let binding = try await store.reader.personalInboxBinding(keys)
                let active = try await store.reader.personalInboxActiveCards(keys, memberNpubsByActorId: memberNpubs)
                let connected = PersonalInboxProtocol.isRuntimeConnected(binding: binding, agents: try await store.reader.workspaceAgents(workspaceId: workspaceId))
                return PersonalInboxViewSnapshot(binding: binding, active: active, agents: agents, runtimeConnected: connected)
            }
            consumeCaptureRequest()
            model.openAgents(workspace, channelIds: []) // targeted: the roster that says whether the CoS is enrolled here
            // Cached cards are already showing; this targeted read and any queued work run in the background.
            if let target, let message = try? await model.syncPersonalInbox(target) { statusNotice = message }
        }
        .onChange(of: model.personalInboxCaptureRequest) { _, _ in consumeCaptureRequest() }
        .task(id: tab) {
            guard tab == .processed, let target, let keys = try? PersonalInboxKeys(boundary: target.boundary) else { processedQuery.pause(); return }
            let workspaceId = workspace.id
            processedQuery.start(store: store, matches: { key in
                (key.workspaceId == nil || key.workspaceId == workspaceId) && [.personalInbox, .members].contains(key.table)
            }) {
                let directory = try await store.reader.directoryMembers(workspaceId: workspaceId)
                let members = Dictionary(directory.filter { !$0.actorId.isEmpty }.map { ($0.actorId, $0.npub) }, uniquingKeysWith: { a, _ in a })
                return try await store.reader.personalInboxProcessedCards(keys, memberNpubsByActorId: members)
            }
        }
        .onDisappear { query.pause(); processedQuery.pause() }
        .sheet(isPresented: $captureOpen) {
            QuickCaptureSheet(
                onCancel: { captureOpen = false },
                onCapture: { text in
                    // The sheet closes only after the local commit; sending continues in the background.
                    guard let target else { return Self.unavailableText }
                    let captureId: String
                    do { captureId = try await model.savePersonalInboxCapture(text: text, in: target) }
                    catch { return PersonalInboxSender.describe(error) }
                    captureOpen = false
                    perform { model, target in try await model.sendPersonalInboxCapture(captureId, in: target) }
                    return nil
                }
            )
        }
        .sheet(isPresented: $agentSetupOpen, onDismiss: { model.openAgents(workspace, channelIds: [], force: true) }) {
            if let binding = snap.binding {
                NStackAgentSetupView(workspace: workspace, presetChannel: (binding.channelId, "Inbox (private)"), presetAgentNpub: binding.assignedCosNpub)
            }
        }
        .sheet(isPresented: $assignOpen) {
            PersonalInboxAssignCosSheet(
                binding: snap.binding,
                agents: snap.agents,
                onDismiss: { assignOpen = false },
                onSave: { agentNpub, displayName, runtimeKind in
                    assignOpen = false
                    perform { model, target in
                        try await model.assignPersonalInboxChiefOfStaff(agentNpub: agentNpub, displayName: displayName, runtimeKind: runtimeKind, in: target)
                    }
                }
            )
        }
    }

    /// Runs an action against the target captured when this screen opened. The local write happens first inside the
    /// action; cancellation is not an error, and every other failure is shown while the capture stays recoverable.
    private func perform(_ action: @escaping @MainActor (AppModel, PersonalInboxTarget) async throws -> String?) {
        statusNotice = nil
        guard let target else { statusNotice = Self.unavailableText; return }
        let model = model
        Task { @MainActor in
            do { if let message = try await action(model, target) { statusNotice = message } }
            catch is CancellationError {}
            catch { statusNotice = PersonalInboxSender.describe(error) }
        }
    }

    private func consumeCaptureRequest() {
        guard let request = model.personalInboxCaptureRequest, request == target?.boundary.id else { return }
        model.personalInboxCaptureRequest = nil
        captureOpen = true
    }

    static let unavailableText = "Inbox needs this workspace to be connected through NStack app data. Reconnect or update the workspace to capture here."

    private var unavailableBanner: some View {
        Text(Self.unavailableText)
            .font(.amb(.footnote))
            .foregroundStyle(Amb.mutedForeground)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .accessibilityIdentifier("inbox.unavailable")
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Inbox")
                .font(.amb(.title3).weight(.bold))
                .foregroundStyle(Amb.foreground)
            Spacer()
            tabButton(title: "Active (\(snap.active.count))", target: .active, id: "inbox.tab.active")
            tabButton(title: tab == .processed ? "Processed (\(processedQuery.value.count))" : "Processed", target: .processed, id: "inbox.tab.processed")
            Button {
                perform { model, target in try await model.syncPersonalInbox(target) }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.amb(.subheadline).weight(.semibold))
                    .foregroundStyle(Amb.mutedForeground)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(target == nil)
            .help("Refresh Inbox")
            .accessibilityLabel("Refresh Inbox")
            .accessibilityIdentifier("inbox.refresh")

            Button {
                captureOpen = true
            } label: {
                Label("Capture", systemImage: "plus")
                    .font(.amb(.subheadline).weight(.semibold))
                    .foregroundStyle(Amb.primaryForeground)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Amb.primaryButton, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
            }
            .buttonStyle(.plain)
            .disabled(target == nil)
            .keyboardShortcut("n", modifiers: [.command])
            .help("Capture to Inbox")
            .accessibilityLabel("Capture to Inbox")
            .accessibilityIdentifier("inbox.fab.capture")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func tabButton(title: String, target: InboxTab, id: String) -> some View {
        let selected = tab == target
        return Button {
            tab = target
        } label: {
            Text(title)
                .font(.amb(.footnote).weight(selected ? .bold : .medium))
                .foregroundStyle(selected ? Amb.selectedForeground : Amb.mutedForeground)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(selected ? Amb.selectedFill : Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    private func noticeBanner(_ notice: String) -> some View {
        HStack(spacing: 8) {
            Text(notice)
                .font(.amb(.footnote))
                .foregroundStyle(Amb.warning)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss") { statusNotice = nil }
                .font(.amb(.caption).weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(Amb.mutedForeground)
        }
        .padding(10)
        .background(Amb.warningBackground, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
        .accessibilityIdentifier("inbox.notice")
    }

    /// Whether the assigned CoS can actually receive captures, stated truthfully from enrolment records.
    private func runtimeSetupNote(_ binding: PersonalInboxBinding, cos: String) -> (text: String, connect: Bool)? {
        switch binding.runtimeKind {
        case "autopilot":
            if snap.runtimeConnected { return nil }
            return ("\(cosDisplayName) is not connected to this Inbox on Autopilot yet. Captures are kept, but preparation will not start until you connect it.", true)
        case "cloud":
            return ("Cloud preparation starts once the Cloud host is enabled for this Inbox by its operator. Captures are kept until then.", false)
        default:
            return ("Choose the runtime that prepares your Inbox (Change).", false)
        }
    }

    @ViewBuilder
    private var cosBanner: some View {
        if let binding = snap.binding, let cos = binding.assignedCosNpub {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("Chief of Staff: \(cosDisplayName) · \(binding.runtimeKind.map { $0 == "autopilot" ? "Autopilot" : "Cloud" } ?? "runtime not chosen")")
                        .font(.amb(.caption))
                        .foregroundStyle(Amb.mutedForeground)
                        .accessibilityIdentifier("inbox.cosSummary")
                    Spacer()
                    if !snap.agents.isEmpty {
                        Button("Change") { assignOpen = true }
                            .font(.amb(.caption).weight(.semibold))
                            .buttonStyle(.plain)
                            .foregroundStyle(Amb.primaryText)
                            .accessibilityIdentifier("inbox.changeCos")
                    }
                }
                if let note = runtimeSetupNote(binding, cos: cos) {
                    HStack(spacing: 8) {
                        Text(note.text)
                            .font(.amb(.footnote))
                            .foregroundStyle(Amb.warning)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if note.connect {
                            Button("Connect") { agentSetupOpen = true }
                                .font(.amb(.footnote).weight(.semibold))
                                .buttonStyle(.plain)
                                .foregroundStyle(Amb.primaryText)
                                .accessibilityIdentifier("inbox.connectRuntime")
                        }
                    }
                    .padding(8)
                    .background(Amb.warningBackground, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
                    .accessibilityIdentifier("inbox.runtimeSetup")
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
        } else {
            HStack(spacing: 10) {
                Text(snap.agents.isEmpty
                     ? "No Chief of Staff assigned yet. Captures stay here. Add an agent to this workspace, then assign it to prepare proposals."
                     : "No Chief of Staff assigned yet. Captures stay here; assign a workspace agent to prepare proposals.")
                    .font(.amb(.footnote))
                    .foregroundStyle(Amb.mutedForeground)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !snap.agents.isEmpty {
                    Button("Assign") { assignOpen = true }
                        .font(.amb(.footnote).weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(Amb.primaryText)
                        .accessibilityIdentifier("inbox.assignCos")
                }
            }
            .padding(10)
            .background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .accessibilityIdentifier("inbox.unassignedBanner")
        }
    }

    private var processedSearchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.amb(.footnote))
                .foregroundStyle(Amb.mutedForeground)
            TextField("Search processed captures, decisions, destinations…", text: $searchText)
                .textFieldStyle(.plain)
                .font(.amb(.subheadline))
                .accessibilityIdentifier("inbox.processed.search")
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Amb.mutedForeground)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
        .overlay(RoundedRectangle(cornerRadius: Amb.radiusControl).stroke(Amb.border, lineWidth: 1))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var contentBody: some View {
        if tab == .active {
            if snap.active.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "tray")
                        .font(.system(size: 32))
                        .foregroundStyle(Amb.mutedForeground)
                    Text("Your Inbox is clear")
                        .font(.amb(.headline))
                        .foregroundStyle(Amb.foreground)
                        .accessibilityIdentifier("inbox.empty")
                    Text("Click + to capture a thought without deciding where it belongs.")
                        .font(.amb(.footnote))
                        .foregroundStyle(Amb.mutedForeground)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(snap.active) { card in
                            PersonalInboxActiveCardView(
                                card: card,
                                cosName: cosDisplayName,
                                canChatHandoff: snap.binding?.assignedCosNpub != nil,
                                onSelectOption: { option in
                                    perform { model, target in
                                        try await model.selectPersonalInboxOption(card: card, proposal: card.proposal, option: option, in: target)
                                    }
                                },
                                onChatHandoff: {
                                    let binding = snap.binding
                                    perform { model, target in try await model.handoffPersonalInboxToCosChat(card: card, binding: binding, in: target) }
                                },
                                onArchive: {
                                    perform { model, target in try await model.archivePersonalInboxCapture(card: card, in: target) }
                                },
                                onRetry: {
                                    perform { model, target in try await model.retryPersonalInboxCard(card: card, in: target) }
                                }
                            )
                        }
                    }
                    .padding(16)
                }
                .accessibilityIdentifier("inbox.active.list")
            }
        } else {
            if filteredProcessed.isEmpty {
                VStack(spacing: 8) {
                    Text(searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                         ? "No processed captures yet."
                         : "No processed captures match \"\(searchText)\".")
                        .font(.amb(.subheadline))
                        .foregroundStyle(Amb.mutedForeground)
                        .accessibilityIdentifier("inbox.processed.empty")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(filteredProcessed) { card in
                            PersonalInboxProcessedCardView(card: card) { channelId, threadId in
                                model.openInChat(channelId: channelId, threadId: threadId)
                            }
                        }
                    }
                    .padding(16)
                }
                .accessibilityIdentifier("inbox.processed.list")
            }
        }
    }
}

private struct PersonalInboxActiveCardView: View {
    let card: PersonalInboxCard
    let cosName: String
    let canChatHandoff: Bool
    let onSelectOption: (PersonalInboxOption) -> Void
    let onChatHandoff: () -> Void
    let onArchive: () -> Void
    let onRetry: () -> Void

    @State private var inspectOpen = false

    private var submitting: Bool { card.preparationState == .submitting }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Primary: original human capture dominates + quick Chat handoff icon
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(card.sourceBody)
                        .font(.amb(.body).weight(.medium))
                        .foregroundStyle(Amb.foreground)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("inbox.card.body.\(card.capture.id)")

                    if !card.attachmentsSummary.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(card.attachmentsSummary, id: \.self) { name in
                                Text("Attachment: \(name)")
                                    .font(.amb(.caption2))
                                    .foregroundStyle(Amb.secondaryForeground)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Amb.muted, in: RoundedRectangle(cornerRadius: 6))
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        Text(String(card.capture.capturedAt.prefix(16)).replacingOccurrences(of: "T", with: " "))
                            .font(.amb(.caption))
                            .foregroundStyle(Amb.mutedForeground)
                        if card.isPendingOffline {
                            Text("Queued offline")
                                .font(.amb(.caption).weight(.medium))
                                .foregroundStyle(Amb.warning)
                                .accessibilityIdentifier("inbox.card.offline.\(card.capture.id)")
                        }
                        PersonalInboxStatusChip(state: card.preparationState, id: card.capture.id)
                    }
                }
                Spacer(minLength: 0)
                if canChatHandoff {
                    Button(action: onChatHandoff) {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.amb(.subheadline))
                            .foregroundStyle(Amb.primaryText)
                            .frame(width: 34, height: 34)
                            .background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
                    }
                    .buttonStyle(.plain)
                    .disabled(submitting)
                    .help("Discuss in \(cosName) DM")
                    .accessibilityLabel("Discuss in \(cosName) DM")
                    .accessibilityIdentifier("inbox.chat.\(card.capture.id)")
                }
            }

            // Primary action area: numbered next-step options (Option 1 = recommendation; tap executes immediately)
            if let proposal = card.proposal {
                let orderedOptions = proposal.options.sorted { $0.presentationOrder < $1.presentationOrder }
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(orderedOptions) { option in
                        let enabled = !submitting && option.isSupportedPayload
                        let highlighted = option.isRecommendation && enabled
                        Button {
                            onSelectOption(option)
                        } label: {
                            HStack(alignment: .center, spacing: 10) {
                                Text("\(option.presentationOrder).")
                                    .font(.amb(.subheadline).weight(.bold))
                                    .foregroundStyle(highlighted ? Amb.primaryForeground : Amb.foreground)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.label)
                                        .font(.amb(.subheadline).weight(option.isRecommendation ? .semibold : .medium))
                                        .foregroundStyle(highlighted ? Amb.primaryForeground : Amb.foreground)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Text(optionSubtitle(option))
                                        .font(.amb(.caption))
                                        .foregroundStyle(highlighted ? Amb.primaryForeground.opacity(0.85) : Amb.mutedForeground)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(highlighted ? Amb.primaryButton : Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!enabled)
                        .accessibilityIdentifier("inbox.option.\(card.capture.id).\(option.optionKey)")
                    }
                }

                // Secondary: concise CoS interpretation & inspectable prepared details
                VStack(alignment: .leading, spacing: 4) {
                    Text(proposal.interpretation)
                        .font(.amb(.footnote))
                        .foregroundStyle(Amb.mutedForeground)

                    HStack(spacing: 12) {
                        Button(inspectOpen ? "Hide details" : "Inspect details") {
                            inspectOpen.toggle()
                        }
                        .font(.amb(.caption).weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(Amb.primaryText)
                        .accessibilityIdentifier("inbox.inspect.\(card.capture.id)")

                        Button("Archive", action: onArchive)
                            .font(.amb(.caption))
                            .buttonStyle(.plain)
                            .foregroundStyle(Amb.mutedForeground)
                            .disabled(submitting)
                            .accessibilityIdentifier("inbox.archive.\(card.capture.id)")
                    }
                }

                if inspectOpen {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Prepared outgoing instructions (signed as you on click):")
                            .font(.amb(.caption).weight(.semibold))
                            .foregroundStyle(Amb.foreground)
                        ForEach(orderedOptions) { option in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(option.presentationOrder). \(option.destinationLabel) (\(option.actionKind))")
                                    .font(.amb(.caption).weight(.semibold))
                                    .foregroundStyle(Amb.foreground)
                                Text(option.preparedBody)
                                    .font(.amb(.footnote))
                                    .foregroundStyle(Amb.secondaryForeground)
                                    .textSelection(.enabled)
                                if !option.preparedMentions.isEmpty {
                                    Text("Routing: " + option.preparedMentions.map { "\($0.label) (\($0.type))" }.joined(separator: ", "))
                                        .font(.amb(.caption))
                                        .foregroundStyle(Amb.mutedForeground)
                                }
                            }
                        }
                        if !card.coverageGaps.isEmpty {
                            Text("Context gaps: " + card.coverageGaps.joined(separator: "; "))
                                .font(.amb(.caption))
                                .foregroundStyle(Amb.warning)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
                    .accessibilityIdentifier("inbox.inspect.body.\(card.capture.id)")
                }
            }

            // Error / recovery controls without ever losing the capture
            if card.preparationError != nil || card.preparationState == .failed || card.preparationState == .expired {
                HStack(spacing: 10) {
                    Text(card.preparationError ?? "Preparation stalled or failed. Your capture is safely preserved.")
                        .font(.amb(.footnote))
                        .foregroundStyle(Amb.warning)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Retry", action: onRetry)
                        .font(.amb(.footnote).weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(Amb.primaryText)
                        .accessibilityIdentifier("inbox.retry.\(card.capture.id)")
                }
                .padding(8)
                .background(Amb.warningBackground, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
            }
        }
        .padding(14)
        .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
        .overlay(RoundedRectangle(cornerRadius: Amb.radiusControl).stroke(Amb.border, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inbox.card.\(card.capture.id)")
    }

    private func optionSubtitle(_ option: PersonalInboxOption) -> String {
        if !option.isSupportedPayload {
            return "Unsupported payload (\(option.actionKind) v\(option.payloadVersion))"
        }
        if option.isRecommendation {
            return "Recommended · \(option.destinationLabel)"
        }
        return option.destinationLabel
    }
}

private struct PersonalInboxStatusChip: View {
    let state: PreparationDisplayState
    let id: String

    private var presentation: (String, Color) {
        switch state {
        case .unassigned: ("Unassigned", Amb.mutedForeground)
        case .awaiting: ("Awaiting CoS", Amb.mutedForeground)
        case .preparing: ("Preparing…", Amb.primaryText)
        case .ready: ("Ready", Amb.primaryText)
        case .submitting: ("Sending…", Amb.primaryText)
        case .failed: ("Attention needed", Amb.destructive)
        case .expired: ("Expired", Amb.warning)
        }
    }

    var body: some View {
        let (label, color) = presentation
        Text(label)
            .font(.amb(.caption).weight(.medium))
            .foregroundStyle(color)
            .accessibilityIdentifier("inbox.status.\(id)")
    }
}

private struct PersonalInboxProcessedCardView: View {
    let card: PersonalInboxCard
    let onOpenDestination: (String, String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(card.sourceBody)
                .font(.amb(.subheadline).weight(.medium))
                .foregroundStyle(Amb.foreground)
                .textSelection(.enabled)
            if let outgoing = card.selection?.selectedOutgoingBody {
                Text("Sent: \(outgoing)")
                    .font(.amb(.footnote))
                    .foregroundStyle(Amb.secondaryForeground)
                    .lineLimit(3)
            }
            HStack {
                Text(card.capture.disposition == "archived" ? "Archived" : "Processed · \(card.handoff?.destinationLabel ?? card.selection?.selectionKind ?? "Done")")
                    .font(.amb(.caption))
                    .foregroundStyle(Amb.mutedForeground)
                Spacer()
                if let destChannel = card.handoff?.destinationChannelId {
                    Button("Open destination") {
                        onOpenDestination(destChannel, card.handoff?.destinationThreadId)
                    }
                    .font(.amb(.caption).weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(Amb.primaryText)
                    .accessibilityIdentifier("inbox.processed.open.\(card.capture.id)")
                }
            }
        }
        .padding(14)
        .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
        .overlay(RoundedRectangle(cornerRadius: Amb.radiusControl).stroke(Amb.border, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inbox.processed.\(card.capture.id)")
    }
}

/// Focused Quick Capture modal: text editor with Cancel/Capture only — no title, topic, destination, or agent selection.
struct QuickCaptureSheet: View {
    let onCancel: () -> Void
    /// Saves locally; returns an error message to keep the sheet and its text, or nil once the capture is committed.
    let onCapture: @MainActor (String) async -> String?

    @State private var text = ""
    @State private var saving = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Capture to Inbox")
                .font(.amb(.headline).weight(.semibold))
                .foregroundStyle(Amb.foreground)

            TextEditor(text: $text)
                .font(.amb(.body))
                .focused($focused)
                .frame(minHeight: 110, maxHeight: 220)
                .padding(8)
                .background(Amb.background, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
                .overlay(RoundedRectangle(cornerRadius: Amb.radiusControl).stroke(Amb.border, lineWidth: 1))
                .accessibilityLabel("Capture text")
                .accessibilityIdentifier("inbox.capture.input")

            if let error {
                Text(error)
                    .font(.amb(.footnote))
                    .foregroundStyle(Amb.warning)
                    .accessibilityIdentifier("inbox.capture.error")
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                    .accessibilityIdentifier("inbox.capture.cancel")
                Button(saving ? "Saving…" : "Capture") {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, !saving else { return }
                    saving = true
                    error = nil
                    Task { @MainActor in
                        error = await onCapture(trimmed)
                        saving = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(saving || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("inbox.capture.submit")
            }
        }
        .padding(18)
        .frame(minWidth: 440, idealWidth: 500)
        .background(Amb.card)
        .onAppear { focused = true }
        .interactiveDismissDisabled(saving)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inbox.capture.modal")
    }
}

/// Generic Chief of Staff assignment sheet using approved workspace directory agents and explicit runtime pinning.
private struct PersonalInboxAssignCosSheet: View {
    let binding: PersonalInboxBinding?
    let agents: [PersonalInboxAgentOption]
    let onDismiss: () -> Void
    let onSave: (String?, String?, String?) -> Void

    @State private var selectedNpub: String?
    @State private var selectedRuntime: String

    init(
        binding: PersonalInboxBinding?,
        agents: [PersonalInboxAgentOption],
        onDismiss: @escaping () -> Void,
        onSave: @escaping (String?, String?, String?) -> Void
    ) {
        self.binding = binding
        self.agents = agents
        self.onDismiss = onDismiss
        self.onSave = onSave
        _selectedNpub = State(initialValue: binding?.assignedCosNpub)
        _selectedRuntime = State(initialValue: binding?.runtimeKind ?? "")
    }

    private var canSave: Bool {
        if selectedNpub == nil { return true }
        return selectedRuntime == "autopilot" || selectedRuntime == "cloud"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Personal Inbox Chief of Staff")
                .font(.amb(.headline).weight(.semibold))
                .foregroundStyle(Amb.foreground)

            Text("Choose an approved workspace agent and its exact runtime host. Your private Inbox channel grants contributor-only access (read/write, never manage).")
                .font(.amb(.footnote))
                .foregroundStyle(Amb.mutedForeground)

            VStack(alignment: .leading, spacing: 6) {
                Text("Agent").font(.amb(.caption).weight(.semibold)).foregroundStyle(Amb.mutedForeground)
                Picker("Agent", selection: $selectedNpub) {
                    Text("Unassigned (captures preserved)").tag(String?.none)
                    ForEach(agents) { agent in
                        Text(agent.displayName).tag(Optional(agent.npub))
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("inbox.assign.agentPicker")
            }

            if selectedNpub != nil {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Runtime host (required — prevents dual dispatch)")
                        .font(.amb(.caption).weight(.semibold))
                        .foregroundStyle(Amb.mutedForeground)
                    Picker("Runtime", selection: $selectedRuntime) {
                        Text("Select runtime…").tag("")
                        Text("Autopilot").tag("autopilot")
                        Text("Cloud").tag("cloud")
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("inbox.assign.runtimePicker")
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: onDismiss)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    let display = agents.first(where: { $0.npub == selectedNpub })?.displayName
                    onSave(selectedNpub, display, selectedNpub != nil ? selectedRuntime : nil)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
                .accessibilityIdentifier("inbox.assign.save")
            }
        }
        .padding(18)
        .frame(minWidth: 420, idealWidth: 480)
        .background(Amb.card)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inbox.assign.modal")
    }
}
