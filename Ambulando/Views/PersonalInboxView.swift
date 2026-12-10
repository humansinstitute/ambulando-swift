import AmbulandoCore
import SwiftUI

private struct PersonalInboxViewSnapshot: Sendable, Equatable {
    var binding: PersonalInboxBinding?
    var active: [PersonalInboxCard] = []
    var agents: [PersonalInboxAgentOption] = []
    /// Agents with a verified roster enrolled in this Inbox channel (see `PersonalInboxProtocol.enrolledAgentNpubs`).
    var enrolledNpubs: Set<String> = []
}

/// Local-first Personal Inbox screen. Renders persisted partitioned SQLite captures/proposals immediately:
/// - Active stack strictly oldest-capture-first (FIFO), new captures join bottom, no age cutoff.
/// - Original capture and numbered next-step options dominate; agent commentary is secondary.
/// - Option 1 is the recommendation; prepared details are inspectable; tapping an option
///   human-signs and submits immediately without a second confirmation dialog.
/// - Chat icon hands off to a new contextual thread in the viewer's canonical CoS DM.
struct PersonalInboxView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    let workspace: WorkspaceRecord
    let store: LocalStore

    @State private var query = LiveQuery<PersonalInboxViewSnapshot>(initial: PersonalInboxViewSnapshot())
    /// Processed history can grow without bound, so it is read only while its tab is shown.
    @State private var processedQuery = LiveQuery<[PersonalInboxCard]>(initial: [])
    @State private var tab: InboxTab = .active
    @State private var searchText = ""
    @State private var captureOpen = false
    @State private var settingsOpen = false
    @State private var agentSetupOpen = false
    /// The workspace's one Chief of Staff as derived from Settings (see `PersonalInboxChiefOfStaff.derive`).
    @State private var cos = PersonalInboxChiefOfStaff.none
    @State private var statusNotice: String?
    /// The workspace runtime this screen was opened for; every action writes there, never to a later selection.
    @State private var target: PersonalInboxTarget?
    /// The runtime lookup has run; before it, "unavailable" would flash for a workspace that does have an Inbox.
    @State private var targetResolved = false
    /// Typed workspaces only: what the workspace's own App Data installation says about the Inbox (nil until first read).
    @State private var typedState: TypedInboxState?
    @State private var hydrated = false
    @State private var refreshing = false
    @State private var reviewOpen = false

    enum InboxTab: String, CaseIterable {
        case active, processed
    }

    private var snap: PersonalInboxViewSnapshot { query.value }

    private var cosDisplayName: String {
        cos.displayName ?? snap.agents.first { $0.npub == cos.npub }?.displayName ?? "Chief of Staff"
    }

    private var isTyped: Bool { target?.typed != nil }

    /// Generic workspaces: the Chief of Staff is enrolled in the Inbox channel. Typed workspaces have no per-Inbox enrolment: the agent
    /// already holds its exact channel grant, so it is connected once the Inbox runtime is pinned (from Settings or by Connect).
    private var runtimeConnected: Bool {
        if isTyped { return cos.isAssigned && (cos.runtimeKind != nil || snap.binding?.runtimeKind != nil) }
        return cos.npub.map { snap.enrolledNpubs.contains($0) } ?? false
    }

    /// Re-derives from the cached Settings assignment and the current binding; the sender uses the same derivation.
    private func refreshCos() async {
        guard let target else { cos = .none; return }
        let next = await target.sender.derivedChiefOfStaff(binding: snap.binding)
        if next != cos { cos = next }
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
                if targetResolved { unavailableBanner }
            } else {
                typedBanner
                if typedReady, target?.viewerIsOwner == true {
                    ChiefOfStaffTablesStatusRow(onlyWhenActionable: true)
                }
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
            targetResolved = true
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
                let enrolled = PersonalInboxProtocol.enrolledAgentNpubs(workspaceId: workspaceId, channelId: keys.channelId,
                                                                        agents: try await store.reader.workspaceAgents(workspaceId: workspaceId))
                return PersonalInboxViewSnapshot(binding: binding, active: active, agents: agents, enrolledNpubs: enrolled)
            }
            consumeCaptureRequest()
            model.openAgents(workspace, channelIds: []) // targeted: the roster that says whether the CoS is enrolled here
            // Cached cards are already showing; this targeted read and any queued work run in the background.
            // An assigned Chief of Staff with no Inbox binding yet is provisioned from that assignment, never asked for again.
            await refreshCos()
            await refreshInbox(provisionIfMissing: cos.reconcile && cos.isAssigned)
            // The assignment may have changed in Settings (or on another device): refresh it, then follow it.
            let before = cos
            await model.chiefOfStaffModel(for: workspace)?.refresh()
            await refreshCos()
            if cos != before, cos.reconcile { await refreshInbox(provisionIfMissing: cos.isAssigned) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refreshInbox() } }
        }
        .task(id: snap.binding) { await refreshCos() }
        .task(id: "\(cos.npub ?? "")|\(cos.runtimeKind ?? "")|\(snap.enrolledNpubs.sorted())") { await bindEnrolledRuntime() }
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
            if let target, let keys = try? PersonalInboxKeys(boundary: target.boundary) {
            QuickCaptureSheet(
                workspace: workspace, store: store, boundary: target.boundary, channelId: keys.channelId,
                cosNpub: cos.npub, cosName: cosDisplayName,
                onCancel: { captureOpen = false },
                onCapture: { text, mentions in
                    // The sheet closes only after the local commit; sending continues in the background.
                    let captureId: String
                    do { captureId = try await model.savePersonalInboxCapture(text: text, mentions: mentions, in: target) }
                    catch { return PersonalInboxSender.describe(error) }
                    captureOpen = false
                    perform { model, target in try await model.sendPersonalInboxCapture(captureId, in: target) }
                    return nil
                }
            )
            }
        }
        .sheet(isPresented: $agentSetupOpen, onDismiss: { model.openAgents(workspace, channelIds: [], force: true) }) {
            if let target, let keys = try? PersonalInboxKeys(boundary: target.boundary) {
                NStackAgentSetupView(workspace: workspace, presetChannel: (keys.channelId, "Inbox (private)"), presetAgentNpub: cos.npub)
            }
        }
        .sheet(isPresented: $reviewOpen) {
            if let target {
                TypedInboxReviewSheet(target: target) { message in
                    if let message { statusNotice = message }
                    Task { @MainActor in typedState = await model.refreshTypedInboxState(target) }
                }
            }
        }
        .sheet(isPresented: $settingsOpen) {
            if let connection = model.connection { WorkspaceManagementView(workspace: workspace, connection: connection) }
        }
    }

    private func refreshInbox(provisionIfMissing: Bool = false) async {
        guard !refreshing, let target, target.isCurrent, model.personalInboxSelected else { return }
        refreshing = true
        defer { refreshing = false }
        if target.typed != nil { typedState = await model.refreshTypedInboxState(target) }
        do {
            let notice = try await model.syncPersonalInbox(target, provisionIfMissing: provisionIfMissing)
            let hydrated = await target.sender.hydrated
            guard !Task.isCancelled, target.isCurrent else { return }
            statusNotice = notice
            self.hydrated = hydrated
        } catch is CancellationError {
        } catch {
            guard target.isCurrent else { return }
            statusNotice = PersonalInboxSender.describe(error)
        }
    }

    /// Enrollment is the connection, not an assignment: once the workspace's own Chief of Staff is verifiably enrolled in this
    /// Inbox channel, the binding records the Autopilot runtime. Nothing is chosen and no authority is created here.
    private func bindEnrolledRuntime() async {
        guard let target, cos.reconcile, let npub = cos.npub, cos.runtimeKind == nil, snap.enrolledNpubs.contains(npub),
              snap.binding?.assignedCosNpub == npub else { return }
        _ = try? await model.bindPersonalInboxRuntime(cosNpub: npub, displayName: cos.displayName, in: target)
        await refreshCos()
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
                Task { await refreshInbox() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.amb(.subheadline).weight(.semibold))
                    .foregroundStyle(Amb.mutedForeground)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(target == nil || refreshing)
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

    /// What is still missing for the assigned Chief of Staff, stated truthfully from enrolment records. Assignment itself is
    /// settled in Settings, so this is only ever a connection state.
    private var runtimeSetupNote: (text: String, connect: Bool)? {
        if runtimeConnected { return nil }
        if isTyped, !typedReady { return nil }   // the update notice above says what is missing
        if cos.runtimeKind == "cloud" {
            return ("Cloud preparation starts once the Cloud host is enabled for this Inbox by its operator. Captures are kept until then.", false)
        }
        return ("\(cosDisplayName) is not connected to this Inbox yet. Captures are kept, but preparation will not start until you connect it.", true)
    }

    /// The Inbox channel must exist before an agent can be enrolled in it; provisioning needs no agent choice.
    private func connectRuntime() {
        guard let target else { statusNotice = Self.unavailableText; return }
        if isTyped, let npub = cos.npub {
            // Typed Connect only pins the Autopilot runtime on the owner's binding for the agent Settings assigned. It never assigns or picks one.
            Task { @MainActor in
                if let message = try? await model.bindPersonalInboxRuntime(cosNpub: npub, displayName: cos.displayName, in: target) { statusNotice = message }
            }
            return
        }
        Task { @MainActor in
            if snap.binding == nil {
                if let message = try? await model.syncPersonalInbox(target, provisionIfMissing: true) { statusNotice = message; return }
            }
            agentSetupOpen = true
        }
    }

    @ViewBuilder
    private var cosBanner: some View {
        if cos.isAssigned {
            VStack(alignment: .leading, spacing: 6) {
                Text("Chief of Staff: \(cosDisplayName) · \(runtimeConnected ? "\(cos.runtimeKind == "cloud" ? "Cloud" : "Autopilot") connected" : cos.runtimeKind == "cloud" ? "Cloud activation is operator-managed" : "not connected to this Inbox")")
                    .font(.amb(.caption))
                    .foregroundStyle(Amb.mutedForeground)
                    .accessibilityIdentifier("inbox.cosSummary")
                if let note = runtimeSetupNote {
                    HStack(spacing: 8) {
                        Text(note.text)
                            .font(.amb(.footnote))
                            .foregroundStyle(Amb.warning)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if note.connect {
                            Button("Connect") { connectRuntime() }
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
                Text("No Chief of Staff is assigned in this workspace. Captures stay here; the assignment is made once in Settings.")
                    .font(.amb(.footnote))
                    .foregroundStyle(Amb.mutedForeground)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Settings") { settingsOpen = true }
                    .font(.amb(.footnote).weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(Amb.primaryText)
                    .accessibilityIdentifier("inbox.openCosSettings")
            }
            .padding(10)
            .background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .accessibilityIdentifier("inbox.unassignedBanner")
        }
    }

    private var typedReady: Bool { if case .ready = typedState { return true }; return false }

    /// Why a typed workspace cannot sync the Inbox yet, from its own installation; the owner is offered the one-time review.
    @ViewBuilder
    private var typedBanner: some View {
        if let target, target.typed != nil, let state = typedState, let notice = PersonalInboxAvailability.notice(for: state) {
            HStack(spacing: 8) {
                Text(notice)
                    .font(.amb(.footnote))
                    .foregroundStyle(Amb.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("inbox.typedNotice")
                if case .needsApproval = state, target.viewerIsOwner {
                    Button("Review the Inbox update") { reviewOpen = true }
                        .font(.amb(.footnote).weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(Amb.primaryText)
                        .accessibilityIdentifier("inbox.typedReview")
                } else {
                    Button("Check again") { Task { await refreshInbox() } }
                        .disabled(refreshing)
                        .font(.amb(.footnote).weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(Amb.mutedForeground)
                        .accessibilityIdentifier("inbox.typedRecheck")
                }
            }
            .padding(10)
            .background(Amb.warningBackground, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("inbox.typedBanner")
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
                    let checked = query.loaded && hydrated && (!isTyped || typedReady) && statusNotice == nil &&
                        model.syncError(forKey: PersonalInboxSender.key) == nil
                    Text(checked ? "Your Inbox is clear" : refreshing ? "Checking Inbox…" : "Inbox hasn’t been checked")
                        .font(.amb(.headline))
                        .foregroundStyle(Amb.foreground)
                        .accessibilityIdentifier("inbox.empty")
                    Text("Use Capture to save a thought without deciding where it belongs.")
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
                                canChatHandoff: cos.isAssigned,
                                onSelectOption: { option in
                                    perform { model, target in
                                        try await model.selectPersonalInboxOption(card: card, proposal: card.proposal, option: option, in: target)
                                    }
                                },
                                onChatHandoff: {
                                    let cos = cos
                                    perform { model, target in try await model.handoffPersonalInboxToCosChat(card: card, cos: cos, in: target) }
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
                    Text(MentionCodec.plain(card.sourceBody))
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
            Text(MentionCodec.plain(card.sourceBody))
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

/// Focused Quick Capture modal: the chat composer's `@` tagging over a text editor with Cancel/Capture only — no title, topic,
/// destination, or agent selection. The picker, search, insertion and canonical tokens are the chat's (`MentionSearchState`,
/// `MentionRanking`, `MentionPicker`, `MentionCodec`) and read only this workspace's authorized local store.
/// Tagging is context: the capture is still sent to the bound Chief of Staff alone, and a tagged agent is never run.
struct QuickCaptureSheet: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore
    let boundary: WorkspaceBoundary
    /// The private Inbox channel (the file refresh the `@` search runs is scoped to it).
    let channelId: String
    let cosNpub: String?
    let cosName: String
    let onCancel: () -> Void
    /// Saves locally; returns an error message to keep the sheet and its text, or nil once the capture is committed.
    let onCapture: @MainActor (String, [Mention]) async -> String?

    @State private var text = ""
    @State private var mentions: [Mention] = []
    @State private var saving = false
    @State private var error: String?
    @State private var focused = false
    @State private var members = LiveQuery<[MentionCandidate]>(initial: [])
    @State private var mentionRevision = LiveQuery<String>(initial: "")
    @State private var search = MentionSearchState()
    @State private var highlighted = 0
    @State private var dismissedAt: String?

    /// Still this workspace, unlocked: otherwise nothing from the lookahead is offered or accepted.
    private var inBoundary: Bool { model.isUnlocked && model.selectedWorkspaceBoundary == boundary && model.selectedWorkspace?.id == boundary.workspaceId }
    private var activeQuery: String? { MentionCodec.activeQuery(in: text, excluding: mentions) }
    private var presentMentions: [Mention] { MentionCodec.present(mentions, in: text) }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var suggestions: [MentionSuggestion] {
        guard inBoundary, text != dismissedAt, let typed = activeQuery else { return [] }
        return search.suggestions(typed: typed, members: members.value, boundary: model.selectedWorkspaceBoundary, revision: mentionRevision.value)
    }

    /// Agents tagged in the thought besides the Chief of Staff, named so the context-only contract is visible before saving.
    private var contextAgents: [PersonalInboxMention] {
        PersonalInboxProtocol.contextAgents(inBody: MentionCodec.encode(text: text, selected: presentMentions).body, cosNpub: cosNpub)
    }

    private func pick(_ mention: Mention) {
        guard inBoundary else { return }
        if !mentions.contains(mention) { mentions.append(mention) }
        text = MentionCodec.complete(text, with: mention)
        highlighted = 0
    }

    private func mentionKey(_ key: ComposerKey) -> Bool {
        let list = suggestions
        guard !list.isEmpty else { return false }
        let index = min(highlighted, list.count - 1)
        switch key {
        case .up: highlighted = (index - 1 + list.count) % list.count
        case .down: highlighted = (index + 1) % list.count
        case .enter, .tab: pick(list[index].mention)
        case .escape: dismissedAt = text
        }
        return true
    }

    private func lookUp() async {
        let workspaceId = boundary.workspaceId, boundary = boundary
        await search.lookUp(typed: activeQuery, model: model, workspace: workspace, workspaceId: workspaceId, channelId: channelId,
                            revision: mentionRevision.value) { [model] in
            model.isUnlocked && model.selectedWorkspaceBoundary == boundary && model.selectedWorkspace?.id == workspaceId
        }
    }

    private func submit() {
        guard !trimmed.isEmpty, !saving else { return }
        saving = true
        error = nil
        let picked = presentMentions
        let sent = text
        Task { @MainActor in
            error = await onCapture(sent, picked)
            saving = false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Capture to Inbox")
                .font(.amb(.headline).weight(.semibold))
                .foregroundStyle(Amb.foreground)

            editor
                .padding(8)
                .background(Amb.background, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
                .overlay(RoundedRectangle(cornerRadius: Amb.radiusControl).stroke(Amb.border, lineWidth: 1))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("inbox.capture.input")

            if let status = search.goalStatus, activeQuery != nil, search.boundary == model.selectedWorkspaceBoundary {
                Text(status).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                    .accessibilityIdentifier("mention.goals.status")
            }
            if !suggestions.isEmpty {
                MentionPicker(suggestions: suggestions, people: members.value, highlighted: min(highlighted, suggestions.count - 1)) { pick($0.mention) }
                    .clipShape(RoundedRectangle(cornerRadius: Amb.radiusControl))
                    .overlay(RoundedRectangle(cornerRadius: Amb.radiusControl).stroke(Amb.border, lineWidth: 1))
            }
            if !presentMentions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ComposerMentionPills(mentions: presentMentions, people: members.value) { mention in
                            text = MentionCodec.removing(mention, from: text)
                            mentions.removeAll { $0 == mention }
                        }
                    }
                }
                .accessibilityIdentifier("inbox.capture.tags")
            }
            if !contextAgents.isEmpty {
                Text("\(contextAgents.map(\.label).joined(separator: ", ")) is tagged as context only. \(cosName) receives this capture; no other agent is run.")
                    .font(.amb(.footnote))
                    .foregroundStyle(Amb.mutedForeground)
                    .accessibilityIdentifier("inbox.capture.contextAgents")
            }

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
                Button(saving ? "Saving…" : "Capture") { submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: [.command])
                    .disabled(saving || trimmed.isEmpty || !inBoundary)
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
        .task(id: boundary) {
            let workspaceId = boundary.workspaceId
            mentionRevision.start(store: store, matches: {
                $0.table == .access || ($0.workspaceId == workspaceId && [.files, .docs, .tasks, .threads, .channels, .scopes].contains($0.table))
            }) {
                String(store.changes.revisions.value(of: [.access, .files, .docs, .tasks, .threads, .channels, .scopes]))
            }
            members.start(store: store, matches: { ([.members, .agents].contains($0.table) && $0.workspaceId == workspaceId) || $0.table == .profiles }) {
                async let people = store.reader.people(workspaceId: workspaceId)
                let members = try await store.reader.directoryMembers(workspaceId: workspaceId)
                let directory = try await people
                return members.map { MentionCandidate(member: $0, person: directory.person($0.npub)) }
            }
        }
        .onDisappear { members.pause(); mentionRevision.pause() }
        .onChange(of: activeQuery) { _, _ in highlighted = 0 }
        .task(id: "\(model.selectedWorkspaceBoundary?.id ?? "")|\(model.isUnlocked)|\(activeQuery ?? "")|\(mentionRevision.value)") { await lookUp() }
    }

    private var textBinding: Binding<String> {
        Binding(get: { text }, set: { new in
            // Backspace inside a picked name removes the whole name, as in chat.
            let typed = MentionCodec.wholeMentionDeletion(old: text, new: new, mentions: mentions) ?? new
            if typed != text { text = typed }
        })
    }

    @ViewBuilder private var editor: some View {
        #if os(macOS)
        let height = 110 * TextScale.shared.factor
        ComposerTextView(text: textBinding, focused: $focused, placeholder: "What’s on your mind? Type @ to tag", plainKeyboard: model.fixture?.plainKeyboard == true,
                         onPasteItems: { _ in [] }, onSubmit: submit, onPickerKey: mentionKey, pickerOpen: !suggestions.isEmpty,
                         mentionTokens: presentMentions.map(\.visible), fixedHeight: height, formField: true, onCancel: onCancel,
                         identifier: "inbox.capture.field")
            .frame(height: height)
        #else
        ComposerTextView(text: textBinding, focused: $focused, placeholder: "What’s on your mind? Type @ to tag", plainKeyboard: model.fixture?.plainKeyboard == true,
                         onPasteItems: { _ in [] }, onPickerKey: mentionKey, pickerOpen: !suggestions.isEmpty,
                         mentionTokens: presentMentions.map(\.visible))
            .frame(minHeight: 110)
        #endif
    }
}

/// The workspace manager's review of the Inbox update: exactly what the reviewed manifest adds, keeps and permits, with its full
/// checksum. Opening or cancelling this sheet changes nothing; one tap on the confirming button runs stage, checksum comparison,
/// approval and read-back. Tower decides whether this account may approve (`workspace.manage`).
private struct TypedInboxReviewSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let target: PersonalInboxTarget
    let finished: (String?) -> Void
    @State private var offer: TypedInboxOffer?
    @State private var approving = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review the Inbox update")
                .font(.amb(.title3).weight(.bold))
                .accessibilityIdentifier("inbox.review.title")
            switch offer {
            case nil:
                ProgressView("Checking this workspace…").accessibilityIdentifier("inbox.review.loading")
            case .nothing(let message)?:
                Text(message).font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground).accessibilityIdentifier("inbox.review.nothing")
            case .offer(let profile, let summary)?:
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("This one-time, permanent update lets the workspace keep your private Inbox in Ambulando App Data. It is additive: existing data and other clients keep working, and it cannot be undone.")
                            .font(.amb(.subheadline))
                        section("Adds \(summary.addedTables.count) tables", summary.addedTables)
                        section("Keeps unchanged", summary.preservedTables)
                        section("Who can do what in your Inbox channel", [
                            "You: " + summary.ownerPermissions.joined(separator: ", "),
                            "Your Chief of Staff: " + summary.chiefOfStaffPermissions.joined(separator: ", "),
                            "Nobody else has any access.",
                        ])
                        section("Table permissions", summary.verbs.sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value)" })
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Version \(summary.version) over installed version \(summary.baseVersion)").font(.amb(.footnote).weight(.semibold))
                            Text("Checksum").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                            Text(summary.sha256).font(.system(.footnote, design: .monospaced)).textSelection(.enabled).accessibilityIdentifier("inbox.review.checksum")
                            Text("Installed base \(summary.baseSha256)").font(.system(.caption2, design: .monospaced)).foregroundStyle(Amb.mutedForeground).textSelection(.enabled)
                        }
                    }
                }
                if let failure { Text(failure).font(.amb(.footnote)).foregroundStyle(Amb.warning).accessibilityIdentifier("inbox.review.failure") }
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss(); finished(nil) }
                        .keyboardShortcut(.cancelAction)
                        .disabled(approving)
                        .accessibilityIdentifier("inbox.review.cancel")
                    Button(approving ? "Approving…" : "Approve version \(summary.version)") {
                        approving = true
                        Task { @MainActor in
                            let outcome = await model.approveTypedInbox(target, profile: profile)
                            approving = false
                            if let message = outcome.failure { failure = message } else { dismiss(); finished(outcome.notice) }
                        }
                    }
                    .disabled(approving)
                    .accessibilityIdentifier("inbox.review.approve")
                }
            }
            if case .nothing? = offer {
                HStack { Spacer(); Button("Close") { dismiss(); finished(nil) }.keyboardShortcut(.cancelAction).accessibilityIdentifier("inbox.review.close") }
            }
        }
        .padding(20)
        .frame(minWidth: 460, idealWidth: 520, minHeight: 360)
        .task { offer = await model.typedInboxOffer(target) }
    }

    private func section(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.amb(.footnote).weight(.semibold))
            ForEach(lines, id: \.self) { Text($0).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground).textSelection(.enabled) }
        }
    }
}
