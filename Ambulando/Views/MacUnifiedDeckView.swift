#if os(macOS)
import AmbulandoCore
import SwiftUI
import UniformTypeIdentifiers

/// One entry per retained Deck. Array equality is constant time for unchanged copy-on-write storage.
private final class DeckProjectionCache {
    struct Input: Equatable {
        let items: [DeckActivity.Item]
        let kinds: Set<DeckActivity.Kind>
        let scope: DeckActivity.ScopeFilter
        let query: String
        let history: Bool
        let visible: Int
        let calendar: Calendar
        let day: Date
    }

    struct Row: Identifiable {
        let item: DeckActivity.Item
        let heading: String?
        var id: String { item.id }
    }

    struct Projection {
        let filtered, dismissed: [DeckActivity.Item]
        let dismissedIDs: Set<String>
        let rows: [Row]
    }

    private var entry: (Input, Projection)?

    func projection(_ input: Input) -> Projection {
        if let entry, entry.0 == input { return entry.1 }
        let matching = DeckActivity.filter(input.items, kinds: input.kinds, scope: input.scope, query: input.query)
        let filtered = input.history ? matching : matching.filter { !$0.isDismissed }
        // Split after grouping so a day spanning the boundary keeps a single heading.
        var rows = [Row]()
        for (day, items) in DeckActivity.groupedByDay(filtered.prefix(input.visible), now: input.day, calendar: input.calendar) {
            for (index, item) in items.enumerated() {
                rows.append(Row(item: item, heading: index == 0 ? day : nil))
            }
        }
        let result = Projection(filtered: filtered, dismissed: input.history ? [] : matching.filter(\.isDismissed),
            dismissedIDs: Set(input.items.lazy.filter(\.isDismissed).map(\.id)),
            rows: rows)
        entry = (input, result)
        return result
    }
}

/// Unified Mac Deck: one experience across Workspace (`context == .home`) and Channel/Scope contexts.
/// Preserves local-first reads (`SyncEngine → SQLite → LiveQuery → SwiftUI`), personal briefing ACL isolation,
/// strict `in_progress` 5-task summary with scoped Kanban handoff, and filter/scroll restoration across navigation.
struct MacUnifiedDeckView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.behindModal) private var behindModal
    let workspace: WorkspaceRecord
    let store: LocalStore

    @State private var projections = DeckProjectionCache()
    @State private var clockRevision = 0
    @State private var snapshot = LiveQuery<DeckInboxSnapshot>(initial: DeckInboxSnapshot())
    @State private var scopeFilter: DeckActivity.ScopeFilter = .all
    @State private var kinds = Set(DeckActivity.Kind.allCases)
    @State private var history = false
    @State private var searchDraft = ""
    @State private var query = ""
    @State private var visible = DeckInbox.pageSize
    @State private var showDismissed = false
    @State private var undo: DeckActivity.Item?
    @State private var notice: String?
    @State private var selection: MacDeckSelection?
    @State private var filterPopover = false
    @State private var searchExpanded = false
    @State private var briefingCollapsed = false
    @State private var startedKey: UnifiedDeckContextKey?
    @State private var newDirectScope: ScopeRecord?
    @State private var restoredAnchorKey: String?
    @State private var pendingScrollAnchor: String?

    private var isWorkspaceDeck: Bool { model.context == .home }
    private var memoryKey: String { "\(model.selectedWorkspaceBoundary?.id ?? workspace.id):\(model.context.encoded())" }

    var body: some View {
        let _ = MacHangDiagnostics.shared.mark("deck.inbox.body")
        #if DEBUG
        let _ = { if MacDeckNavigationProbe.enabled && model.mode == .deck { MacDeckNavigationProbe.renderedQuery = ObjectIdentifier(snapshot) } }()
        #endif
        let context = model.context
        let liveInbox = !behindModal
        let queryId = UnifiedDeckQueryIdentity(context: UnifiedDeckContextKey(workspaceId: workspace.id, context: context),
                                               active: model.mode == .deck, liveInbox: liveInbox, history: history)
        let _ = {
            if model.mode == .deck {
                MacHangDiagnostics.shared.deckSelection(AnyHashable(queryId), owner: ObjectIdentifier(snapshot), loaded: snapshot.loaded)
            }
        }()
        let _ = clockRevision
        let calendar: Calendar = {
            var current = Calendar.current
            current.locale = .current
            return current
        }()
        let projection = projections.projection(.init(items: snapshot.value.items, kinds: kinds, scope: scopeFilter,
            query: query, history: history, visible: visible, calendar: calendar, day: calendar.startOfDay(for: Date())))
        let actions = InboxCardActions(workspace: workspace, viewStates: snapshot.value.viewStates, model: model,
                                       offersInbox: !history, onDismissed: { undo = $0 })

        GeometryReader { geometry in
            let wide = geometry.size.width >= 860
            let contentWidth = min(1180, max(320, geometry.size.width - (wide ? 64 : 32)))
            let sideWidth = min(350, max(250, contentWidth * 0.32))
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: isWorkspaceDeck ? 24 : 18) {
                        if isWorkspaceDeck {
                            UnifiedGreetingHeader(workspace: workspace, store: store)
                            UnifiedBriefingCard(workspace: workspace, collapsed: $briefingCollapsed)
                                .id(model.selectedWorkspaceBoundary?.id)
                                .onChange(of: briefingCollapsed) { _, _ in saveMemory() }
                        }

                        if wide {
                            HStack(alignment: .top, spacing: 36) {
                                // Both widths are known here. Avoid probing the entire activity stack
                                // at minimum, ideal and maximum widths on every supporting-card update.
                                activityColumn(projection, actions: actions, wide: true)
                                    .frame(width: contentWidth - sideWidth - 36, alignment: .topLeading)
                                supportingColumn(wide: true)
                                    .frame(width: sideWidth, alignment: .topLeading)
                            }
                        } else {
                            if isWorkspaceDeck {
                                compactSummaryStrip(proxy: proxy)
                            }
                            activityColumn(projection, actions: actions, wide: false)
                            Rectangle().fill(Amb.deckDivider).frame(height: 1).padding(.vertical, 4)
                            supportingColumn(wide: false)
                        }
                    }
                    .frame(maxWidth: 1180, alignment: .leading)
                    .padding(.horizontal, wide ? 32 : 16)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity, alignment: .top)
                }
                .onChange(of: snapshot.loaded) { _, loaded in
                    restoreScrollIfNeeded(proxy: proxy, loaded: loaded)
                }
                .onAppear {
                    restoreScrollIfNeeded(proxy: proxy, loaded: snapshot.loaded)
                }
            }
        }
        .background(Amb.deckPage)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(isWorkspaceDeck ? "home" : "deck.desktop")
        .onChange(of: memoryKey) { selection = nil }
        .onChange(of: model.mode) { selection = nil }
        .onChange(of: model.isUnlocked) { selection = nil }
        .onDisappear { selection = nil }
        .retiresStaleUndo($undo, dismissed: projection.dismissedIDs)
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in clockRevision += 1 }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in clockRevision += 1 }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in clockRevision += 1 }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in clockRevision += 1 }
        .newDirectMessageSheet(scope: $newDirectScope)
        .task(id: queryId) {
            if model.mode == .deck {
                start(context, liveInbox: liveInbox)
            } else {
                snapshot.pause()
                MacHangDiagnostics.shared.deckEvent(.paused, generation: 0)
            }
        }
        .task(id: "\(model.selectedWorkspaceBoundary?.id ?? "none"):\(isWorkspaceDeck)") {
            guard isWorkspaceDeck, let goals = model.goalsModel(for: workspace) else { return }
            await goals.refresh()
            var rapidRetries = 0
            while !Task.isCancelled {
                // Recover promptly if initial workspace cache-epoch setup cancelled the first load.
                if !goals.loaded && goals.error == nil && rapidRetries < 6 {
                    rapidRetries += 1
                    try? await Task.sleep(for: .milliseconds(300))
                } else {
                    try? await Task.sleep(for: .seconds(30))
                }
                guard !Task.isCancelled else { break }
                await goals.refresh()
            }
        }
        .onChange(of: model.identity) { _, state in if case .unlocked = state { refresh(context) } }
        .onChange(of: scopeFilter) { _, _ in visible = DeckInbox.pageSize; saveMemory() }
        .onChange(of: kinds) { _, _ in visible = DeckInbox.pageSize; saveMemory() }
        .onChange(of: history) { _, _ in visible = DeckInbox.pageSize; undo = nil; saveMemory() }
        .onChange(of: query) { _, _ in visible = DeckInbox.pageSize; saveMemory() }
        .onChange(of: showDismissed) { _, _ in saveMemory() }
    }

    // MARK: - Activity Column

    @ViewBuilder
    private func activityColumn(_ projection: DeckProjectionCache.Projection, actions: InboxCardActions, wide: Bool) -> some View {
        let filtered = projection.filtered, dismissedRows = projection.dismissed
        let location = memoryKey
        VStack(alignment: .leading, spacing: 12) {
            if isWorkspaceDeck {
                workspaceActivityBar(wide: wide)
            } else {
                channelActivityBar(wide: wide)
                    .disabled(selection?.running == true)
                if let selection {
                    selectionBar(selection, rows: projection.rows.map(\.item) + (showDismissed ? dismissedRows : []), actions: actions)
                }
            }

            if let notice {
                Text(notice).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                    .accessibilityIdentifier("deck.inbox.notice")
            }
            if let error = model.syncError(forKey: WorkspaceSync.inboxKey(workspace.id)) {
                SyncNote(text: error, tone: .warning)
            }
            if !history, let undo {
                InboxUndoNotice(item: undo, onUndo: { actions.undo($0) }, onExpire: { self.undo = nil })
            }

            if filtered.isEmpty {
                quietEmptyState(dismissedCount: dismissedRows.count)
            } else {
                // Eager work stays bounded even when returning to a deeply expanded Deck.
                VStack(alignment: .leading, spacing: 0) {
                    activityRows(projection.rows.prefix(DeckInbox.pageSize), location: location, actions: actions)
                    if projection.rows.count > DeckInbox.pageSize {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            activityRows(projection.rows.dropFirst(DeckInbox.pageSize), location: location, actions: actions)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            if filtered.count > visible {
                Button(history ? "Load older activity" : "Show more") {
                    visible += DeckInbox.pageSize
                    saveMemory()
                }
                .buttonStyle(.plain)
                .font(.amb(.subheadline).weight(.medium))
                .foregroundStyle(Amb.primaryText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .accessibilityIdentifier("deck.inbox.more")
            }

            if !dismissedRows.isEmpty {
                DismissedHeader(count: dismissedRows.count, open: showDismissed) { showDismissed.toggle() }
                if showDismissed {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(dismissedRows) { item in
                            activityRow(item, location: location, actions: actions, dismissed: true)
                            Rectangle().fill(Amb.deckDivider).frame(height: 1)
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deck.activity")
    }

    private func activityRows(_ rows: ArraySlice<DeckProjectionCache.Row>, location: String, actions: InboxCardActions) -> some View {
        // One child per ID keeps the lazy overflow's count and scroll targets exact across day boundaries.
        ForEach(rows) { row in
            let item = row.item
            VStack(alignment: .leading, spacing: 0) {
                if let day = row.heading {
                    Text(day)
                        .font(.amb(.caption).weight(.medium))
                        .foregroundStyle(Amb.mutedForeground)
                        .padding(.top, item.id == rows.first?.id && rows.startIndex == 0 ? 6 : 16)
                        .padding(.bottom, 6)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("deck.day.\(day)")
                }
                activityRow(item, location: location, actions: actions, dismissed: false)
                    .id(item.id)
                Rectangle().fill(Amb.deckDivider).frame(height: 1)
            }
        }
    }

    private func activityRow(_ item: DeckActivity.Item, location: String, actions: InboxCardActions, dismissed: Bool) -> some View {
        let value = snapshot.value
        let inputs = UnifiedActivityRow.Inputs(owner: ObjectIdentifier(snapshot), location: location,
            clock: clockRevision, dismissed: dismissed, offersInbox: actions.offersInbox, state: actions.viewState(item),
            channel: item.channelId.flatMap { value.channelLabels[$0] },
            agent: item.workingAgentNpub.map { value.people.person($0).name })
        return UnifiedActivityRow(
            inputs: inputs, snapshot: snapshot, item: item, labels: value.channelLabels, workspace: workspace,
            actions: actions, showChannelLabel: model.context.channelId == nil,
            selected: selection?.ids.contains(item.id), busy: selection?.running == true,
            toggle: { selection?.toggle(item.id) },
            onOpen: {
                if !dismissed { pendingScrollAnchor = item.id }
                saveMemory(anchor: item.id)
            }
        ).equatable()
    }

    @ViewBuilder
    private func workspaceActivityBar(wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    workspaceActivityTitle
                    Spacer(minLength: 8)
                    filterDropdownButton
                    scopeSegmentControl
                    workspaceActivityTrailingButtons
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        workspaceActivityTitle
                        Spacer(minLength: 8)
                        workspaceActivityTrailingButtons
                    }
                    HStack(spacing: 8) {
                        filterDropdownButton
                        Spacer(minLength: 4)
                        scopeSegmentControl
                    }
                }
            }
            if searchExpanded || !query.isEmpty {
                inlineSearchField(placeholder: "Filter workspace updates…")
            }
        }
    }

    private var workspaceActivityTitle: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Latest updates")
                .font(.amb(.headline).weight(.semibold))
                .foregroundStyle(Amb.foreground)
                .accessibilityAddTraits(.isHeader)
            Text(history ? "all activity" : "last \(DeckActivity.windowDays) days")
                .font(.amb(.caption))
                .foregroundStyle(Amb.mutedForeground)
                .accessibilityIdentifier("deck.inbox.window")
        }
    }

    private var workspaceActivityTrailingButtons: some View {
        HStack(spacing: 4) {
            Button { searchExpanded.toggle() } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(searchExpanded || !query.isEmpty ? Amb.primaryText : Amb.mutedForeground)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Filter updates")
            .accessibilityLabel("Filter updates")
            .accessibilityIdentifier("deck.search.toggle")
            Button { startNewThread() } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Amb.mutedForeground)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("New thread")
            .accessibilityLabel("New thread")
            .accessibilityIdentifier("deck.inbox.new")
        }
    }

    @ViewBuilder
    private func channelActivityBar(wide: Bool) -> some View {
        let nav = model.navigation.value
        let placeholder: String = {
            if let ch = nav.channel(model.context.channelId) { return "Search #\(nav.label(ch))" }
            if let sc = nav.scope(model.context.scopeId) { return "Search \(sc.name)" }
            return "Search activity"
        }()
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    inlineSearchField(placeholder: placeholder)
                        .frame(minWidth: 160, maxWidth: 260)
                    filterDropdownButton
                    Spacer(minLength: 4)
                    scopeSegmentControl
                    newThreadPrimaryButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        inlineSearchField(placeholder: placeholder)
                        newThreadPrimaryButton
                    }
                    HStack(spacing: 8) {
                        filterDropdownButton
                        Spacer(minLength: 4)
                        scopeSegmentControl
                    }
                }
            }
        }
    }

    private var scopeSegmentControl: some View {
        HStack(spacing: 2) {
            ForEach(DeckActivity.ScopeFilter.allCases, id: \.self) { option in
                let selected = scopeFilter == option
                Button { scopeFilter = option } label: {
                    Text(option.rawValue)
                        .font(.amb(.caption).weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Amb.foreground : Amb.mutedForeground)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(selected ? Amb.selectedFill : Color.clear,
                                    in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("deck.scope.\(option.rawValue.lowercased())")
            }
        }
        .padding(2)
        .background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl + 2, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deck.scope.picker")
    }

    private var filterDropdownButton: some View {
        Button { filterPopover.toggle() } label: {
            HStack(spacing: 5) {
                Text(filterSummaryTitle)
                    .font(.amb(.caption).weight(.medium))
                    .foregroundStyle(Amb.foreground)
                Text("· \(history ? "All" : "\(DeckActivity.windowDays) days")")
                    .font(.amb(.caption))
                    .foregroundStyle(Amb.mutedForeground)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Amb.mutedForeground)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous).stroke(Amb.deckDivider, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Activity filter: \(filterSummaryTitle), \(history ? "All activity" : "Last \(DeckActivity.windowDays) days")")
        .accessibilityIdentifier("deck.filter.trigger")
        .popover(isPresented: $filterPopover, arrowEdge: .bottom) {
            DeckFilterPopover(kinds: $kinds, history: $history, counts: snapshot.value.kindCounts,
                              canSelect: model.context.channelId != nil && selection == nil) {
                filterPopover = false
                selection = MacDeckSelection()
            }
        }
    }

    private func selectionBar(_ current: MacDeckSelection, rows: [DeckActivity.Item], actions: InboxCardActions) -> some View {
        let visibleIDs = Set(rows.map(\.id))
        let count = current.ids.intersection(visibleIDs).count
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(count) selected").monospacedDigit()
                    .accessibilityIdentifier("deck.selection.count")
                if current.running { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { selection = nil }
                    .accessibilityIdentifier("deck.selection.cancel")
            }
            HStack {
                ForEach(MacDeckSelection.Action.allCases, id: \.self) { action in
                    Button(action.rawValue) { apply(action, rows: rows, actions: actions) }
                        .disabled(count == 0 || searchDraft.trimmingCharacters(in: .whitespacesAndNewlines) != query)
                }
            }
            if let message = current.message {
                Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(current.running)
        .onChange(of: visibleIDs, initial: true) { selection?.reconcile(visibleIDs) }
    }

    private func apply(_ action: MacDeckSelection.Action, rows: [DeckActivity.Item], actions: InboxCardActions) {
        guard model.isUnlocked, let connection = model.connection, let writes = model.writes,
              model.selectedWorkspace?.id == workspace.id, model.selectedWorkspace?.appNpub == workspace.appNpub,
              let boundary = model.selectedWorkspaceBoundary else {
            model.notice = "Unlock this workspace to edit activity."
            return
        }
        guard let batch = selection?.begin(rows), !batch.isEmpty else { return }
        let states = Dictionary(uniqueKeysWithValues: batch.compactMap { item in
            actions.viewState(item).map { (item.id, $0) }
        })
        let allActivity = history
        let key = memoryKey
        let context = model.context
        let session = selection?.session
        Task {
            let failures = await writes.applyDeckAction(action, rows: batch, states: states, history: allActivity,
                                                       connection: connection, workspace: workspace)
            guard model.selectedWorkspaceBoundary == boundary else { return }
            if action == .done && batch.contains(where: { $0.kind == .task }) {
                model.openTasks(workspace, scopeId: context.scopeId, channelId: context.channelId, force: true)
            }
            guard key == memoryKey, selection?.session == session, selection?.running == true else {
                if !failures.isEmpty { model.notice = "\(failures.count) activity changes unconfirmed." }
                return
            }
            selection?.finish(total: batch.count, failures: failures)
            if failures.isEmpty { selection = nil }
        }
    }

    private var filterSummaryTitle: String {
        if kinds.count == DeckActivity.Kind.allCases.count { return "Everything" }
        if kinds.isEmpty { return "None" }
        let ordered: [DeckActivity.Kind] = [.chat, .task, .document, .file].filter { kinds.contains($0) }
        return ordered.map { kindDisplayName($0) }.joined(separator: ", ")
    }

    private func kindDisplayName(_ kind: DeckActivity.Kind) -> String {
        switch kind {
        case .chat: "Threads"
        case .task: "Tasks"
        case .document: "Docs"
        case .file: "Files"
        }
    }

    private func inlineSearchField(placeholder: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(Amb.mutedForeground)
                .accessibilityHidden(true)
            TextField(placeholder, text: $searchDraft)
                .textFieldStyle(.plain)
                .font(.amb(.subheadline))
                .foregroundStyle(Amb.foreground)
                .onSubmit { query = searchDraft.trimmingCharacters(in: .whitespacesAndNewlines) }
                .onChange(of: searchDraft) { _, next in
                    query = next.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                .accessibilityLabel(placeholder)
                .accessibilityIdentifier("deck.inbox.search")
            if !searchDraft.isEmpty {
                Button { searchDraft = ""; query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Amb.mutedForeground)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous).stroke(Amb.deckDivider, lineWidth: 1))
    }

    private var newThreadPrimaryButton: some View {
        Button { startNewThread() } label: {
            HStack(spacing: 5) {
                Image(systemName: "square.and.pencil").font(.system(size: 12, weight: .semibold))
                Text("New thread").font(.amb(.caption).weight(.semibold))
            }
            .foregroundStyle(Amb.primaryForeground)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Amb.primaryButton, in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.directMessageCreationScope == nil ? "New thread" : "New direct message")
        .accessibilityIdentifier("deck.inbox.new")
    }

    @ViewBuilder
    private func quietEmptyState(dismissedCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(emptyMessage(dismissed: dismissedCount))
                .font(.amb(.subheadline))
                .foregroundStyle(Amb.mutedForeground)
                .accessibilityIdentifier("deck.inbox.empty")
            if snapshot.loaded {
                HStack(spacing: 10) {
                    if !history && query.isEmpty && scopeFilter == .all && !kinds.isEmpty {
                        Button("Show all activity") { history = true }
                            .buttonStyle(.plain)
                            .font(.amb(.caption).weight(.semibold))
                            .foregroundStyle(Amb.primaryText)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
                            .accessibilityIdentifier("deck.empty.showAll")
                    }
                    if scopeFilter != .all {
                        Button("Show All") { scopeFilter = .all }
                            .buttonStyle(.plain)
                            .font(.amb(.caption).weight(.semibold))
                            .foregroundStyle(Amb.primaryText)
                    }
                    if kinds.isEmpty {
                        Button("Reset types") { kinds = Set(DeckActivity.Kind.allCases) }
                            .buttonStyle(.plain)
                            .font(.amb(.caption).weight(.semibold))
                            .foregroundStyle(Amb.primaryText)
                    }
                    Button("Start a new thread") { startNewThread() }
                        .buttonStyle(.plain)
                        .font(.amb(.caption).weight(.semibold))
                        .foregroundStyle(Amb.primaryText)
                        .accessibilityIdentifier("deck.empty.newThread")
                }
            }
        }
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func emptyMessage(dismissed: Int) -> String {
        if kinds.isEmpty { return "All record types are hidden. Turn on a type in the filter menu to show activity." }
        if !snapshot.loaded { return "Loading activity…" }
        if !query.isEmpty { return "No matches for “\(query)”." }
        if !model.canRead { return "No saved activity here. Unlock to load it." }
        if scopeFilter == .unread { return "You’re all caught up — nothing unread here." }
        if scopeFilter == .mine { return "Nothing assigned to or mentioning you here." }
        if history { return "No activity here yet." }
        return dismissed > 0
            ? "All caught up. Updates you dismissed are under Dismissed."
            : "Quiet over the last \(DeckActivity.windowDays) days."
    }

    // MARK: - Supporting Column

    @ViewBuilder
    private func supportingColumn(wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 26) {
            if isWorkspaceDeck {
                UnifiedGoalsSection(workspace: workspace)
                    .id("section.supporting.goals")
            }
            UnifiedPinnedSection(workspace: workspace, context: model.context)
                .id("section.supporting.pinned")
            UnifiedInProgressSection(
                workspace: workspace,
                context: model.context,
                summary: snapshot.value.inProgress,
                people: snapshot.value.people
            )
            .id("section.supporting.inProgress")
            if isWorkspaceDeck && workspace.isFeatureEnabled(WorkspaceFeature.canvas) {
                UnifiedCanvasesSection(workspace: workspace, store: store)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deck.supporting")
    }

    @ViewBuilder
    private func compactSummaryStrip(proxy: ScrollViewProxy) -> some View {
        let goalsCount = model.goalsModel(for: workspace)?.goals.filter { $0.goal.status == .active }.count ?? 0
        let pinsCount = model.pins.value.items.filter { model.pins.value.isPinned($0.pin.resourceType, $0.pin.resourceId) }.count
        let activeCount = snapshot.value.inProgress.totalCount
        HStack(spacing: 8) {
            summaryChip(title: "Goals", count: goalsCount, id: "deck.compact.goals") {
                withAnimation(.snappy) { proxy.scrollTo("section.supporting.goals", anchor: .top) }
            }
            summaryChip(title: "Pinned", count: pinsCount, id: "deck.compact.pinned") {
                withAnimation(.snappy) { proxy.scrollTo("section.supporting.pinned", anchor: .top) }
            }
            summaryChip(title: "In progress", count: activeCount, id: "deck.compact.inProgress") {
                withAnimation(.snappy) { proxy.scrollTo("section.supporting.inProgress", anchor: .top) }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deck.compact.strip")
    }

    private func summaryChip(title: String, count: Int, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).font(.amb(.caption).weight(.medium)).foregroundStyle(Amb.foreground)
                Text("\(count)").font(.amb(.caption).weight(.semibold)).foregroundStyle(Amb.mutedForeground).monospacedDigit()
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    // MARK: - Helpers & Query Lifecycle

    private func startNewThread() {
        if let scope = model.directMessageCreationScope { newDirectScope = scope; return }
        model.threadCreationFromChat = false
        model.composingThread = true
    }

    private func restoreMemoryIfNeeded(for key: String) {
        if let saved = model.deckMemories[key] {
            scopeFilter = saved.scope
            kinds = saved.kinds
            history = saved.history
            query = saved.query
            searchDraft = saved.query
            visible = saved.visible
            showDismissed = saved.showDismissed
            briefingCollapsed = saved.briefingCollapsed
            pendingScrollAnchor = saved.scrollAnchor
        } else {
            scopeFilter = .all
            kinds = Set(DeckActivity.Kind.allCases)
            history = false
            query = ""
            searchDraft = ""
            visible = DeckInbox.pageSize
            showDismissed = false
            briefingCollapsed = false
            pendingScrollAnchor = nil
        }
    }

    private func saveMemory(anchor: String? = nil) {
        model.deckMemories[memoryKey] = DeckViewMemory(
            scope: scopeFilter,
            kinds: kinds,
            history: history,
            query: query,
            visible: visible,
            showDismissed: showDismissed,
            scrollAnchor: anchor ?? pendingScrollAnchor,
            briefingCollapsed: briefingCollapsed
        )
    }

    private func restoreScrollIfNeeded(proxy: ScrollViewProxy, loaded: Bool) {
        guard loaded, let anchor = pendingScrollAnchor, restoredAnchorKey != "\(memoryKey):\(anchor)" else { return }
        restoredAnchorKey = "\(memoryKey):\(anchor)"
        DispatchQueue.main.async {
            proxy.scrollTo(anchor, anchor: .center)
        }
    }

    private func refresh(_ context: WorkContext) {
        model.openInbox(workspace)
        let store = store, w = workspace.id
        Task {
            let rows = (try? await store.reader.channels(workspaceId: w)) ?? []
            model.openDeckActivity(workspace, channelIds: DeckInboxLoader.scopedChannelIds(context, channels: rows) ?? rows.map(\.id))
        }
        model.openTasks(workspace, scopeId: context.scopeId, channelId: context.channelId, reuseRecent: true)
        model.openDocs(workspace, scopeId: context.scopeId, channelId: context.channelId, reuseRecent: true)
        model.openFiles(workspace, scopeId: context.scopeId, channelId: context.channelId, reuseRecent: true)
    }

    private func start(_ context: WorkContext, liveInbox: Bool) {
        let key = UnifiedDeckContextKey(workspaceId: workspace.id, context: context)
        let resuming = startedKey == key
        if !resuming {
            startedKey = key
            notice = nil
            restoreMemoryIfNeeded(for: memoryKey)
        }
        let w = workspace.id, store = store, viewer = model.connection?.signerNpub, windowed = !history
        let origin = model.connection.flatMap { try? TowerOrigin($0.origin).description }
        let queryId = UnifiedDeckQueryIdentity(context: key, active: model.mode == .deck, liveInbox: liveInbox, history: history)
        let diagnosticGeneration = MacHangDiagnostics.shared.deckStart(AnyHashable(queryId), owner: ObjectIdentifier(snapshot))
        #if DEBUG
        let navigationQueryIdentity = ObjectIdentifier(snapshot)
        let navigationDelay = MacDeckNavigationProbe.delayMilliseconds
        #endif
        snapshot.onLoad = { value in
            MacHangDiagnostics.shared.mark("deck.inbox.loaded")
            MacHangDiagnostics.shared.deckEvent(.accepted, generation: diagnosticGeneration)
            #if DEBUG
            MacDeckNavigationProbe.record(value, workspace: w, context: context, query: navigationQueryIdentity)
            #endif
        }
        snapshot.start(store: store, keepingValue: resuming, matches: { change in
            (change.workspaceId == w || change.workspaceId == nil) &&
                (change.table == .access || (liveInbox && [.threads, .messages, .tasks, .docs, .files, .viewStates, .comments, .channels, .agents, .members, .profiles, .attentionPreferences].contains(change.table)))
        }) { changes, previous in
            MacHangDiagnostics.shared.deckEvent(.readBegan, generation: diagnosticGeneration)
            #if DEBUG
            if navigationDelay > 0 {
                await Task.detached { try? await Task.sleep(for: .milliseconds(navigationDelay)) }.value
            }
            #endif
            do {
                let value: DeckInboxSnapshot
                if let previous, let changes, changes.allSatisfy({ $0.table == .profiles || $0.table == .members }) {
                    value = try await DeckInboxLoader.refreshingDisplays(previous, store: store, workspaceId: w, viewer: viewer)
                } else {
                    value = try await DeckInboxLoader.load(store: store, workspaceId: w, context: context,
                        viewer: viewer, origin: origin, windowed: windowed, scopedDisplays: true)
                }
                MacHangDiagnostics.shared.deckEvent(.readFinished, generation: diagnosticGeneration)
                return value
            } catch {
                MacHangDiagnostics.shared.deckEvent(.readFailed, generation: diagnosticGeneration)
                throw error
            }
        }
        if !resuming { refresh(context) }
    }
}

private struct UnifiedDeckContextKey: Hashable {
    let workspaceId: String
    let context: WorkContext
}

private struct UnifiedDeckQueryIdentity: Hashable {
    let context: UnifiedDeckContextKey
    let active: Bool
    let liveInbox: Bool
    let history: Bool
}

// MARK: - Greeting & Private Daily Briefing

private struct UnifiedGreetingHeader: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore
    @State private var memberName = LiveQuery<String?>(initial: nil)

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(greeting(at: context.date))
                    .font(.amb(.title2).weight(.bold))
                    .foregroundStyle(Amb.foreground)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("deck.greeting")
                Text(dateLabel(context.date))
                    .font(.amb(.subheadline))
                    .foregroundStyle(Amb.mutedForeground)
                    .accessibilityIdentifier("deck.date")
                Spacer(minLength: 0)
            }
        }
        .task(id: model.selectedWorkspaceBoundary?.id) {
            let w = workspace.id, me = model.connection?.signerNpub
            memberName.start(store: store, matches: { $0.workspaceId == w && $0.table == .members }) {
                try await store.reader.members(workspaceId: w).first { $0.npub == me }?.label
            }
        }
        .onDisappear { memberName.stop() }
    }

    private func greeting(at now: Date) -> String {
        let hour = Calendar.current.component(.hour, from: now)
        let part = hour < 12 ? "Good morning" : hour < 18 ? "Good afternoon" : "Good evening"
        let resolved = PersonNamePolicy.usable(model.me.value?.person.name) ?? PersonNamePolicy.usable(memberName.value)
        let first = resolved?.split(separator: " ").first.map(String.init)
        return first.map { "\(part), \($0)" } ?? part
    }

    private func dateLabel(_ now: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "EEEE d MMMM"
        return f.string(from: now)
    }
}

/// The single prominent raised card on Workspace Deck: personal agent Daily Briefing.
/// Strictly private (excluded from channels), fail-closed ACLs, Perth calendar dates, verified offline cache.
private struct UnifiedBriefingCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    let workspace: WorkspaceRecord
    @Binding var collapsed: Bool
    @State private var selectedDay: String?
    @State private var briefing: BriefingModel?
    @State private var authors = LiveQuery<[String: PersonDisplay]>(initial: [:])
    @State private var accessChanges = LiveQuery<String?>(initial: nil)

    private var current: BriefingModel? {
        guard model.isUnlocked, let briefing, briefing.boundary == model.selectedWorkspaceBoundary else { return nil }
        return briefing
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let today = DailyBriefing.day(context.date)
            let day = min(selectedDay ?? today, today)
            let parts = DailyBriefing.calendar.dateComponents([.hour, .minute], from: context.date)
            let due = (parts.hour ?? 0) * 60 + (parts.minute ?? 0) >= 330
            let saved = current?.snapshot
            let entry = saved?.journal.entries[day]
            let authorKey = MacDisplayKey(boundary: model.selectedWorkspaceBoundary?.id,
                                          npubs: saved.map { [$0.journal.authorNpub] } ?? [])
            let authorDisplay: PersonDisplay? = saved.map { snap in
                authors.value[snap.journal.authorNpub]
                    ?? PersonDisplay(npub: snap.journal.authorNpub, name: "Rick", avatarURL: nil, nameSource: .agent)
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    if let authorDisplay {
                        PersonAvatar(person: authorDisplay, size: 22)
                    } else {
                        Text("R")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Amb.monogramForeground)
                            .frame(width: 22, height: 22)
                            .background(Amb.monogram, in: RoundedRectangle(cornerRadius: 5))
                            .accessibilityHidden(true)
                    }
                    Text("Daily briefing")
                        .font(.amb(.subheadline).weight(.semibold))
                        .foregroundStyle(Amb.foreground)
                        .accessibilityAddTraits(.isHeader)
                    if let entry, let authorDisplay {
                        Text(byline(author: authorDisplay.name, generatedAt: entry.generatedAt))
                            .font(.amb(.caption))
                            .foregroundStyle(Amb.mutedForeground)
                            .lineLimit(1)
                            .accessibilityIdentifier("home.briefing.byline")
                    }
                    HStack(spacing: 3) {
                        Image(systemName: "lock.fill").font(.system(size: 9))
                        Text("Only you").font(.amb(.caption2).weight(.medium))
                    }
                    .foregroundStyle(Amb.mutedForeground)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Amb.muted, in: Capsule())
                    .accessibilityIdentifier("home.briefing.privacy")

                    Spacer(minLength: 8)

                    HStack(spacing: 4) {
                        Button { move(day, by: -1) } label: {
                            Image(systemName: "chevron.left").font(.system(size: 11, weight: .medium))
                                .frame(width: 24, height: 24).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(Amb.mutedForeground)
                        .accessibilityLabel("Previous day").accessibilityIdentifier("home.briefing.previous")

                        Text(day == today ? "Today" : GoalFormat.short(day) ?? day)
                            .font(.amb(.caption).weight(.medium))
                            .foregroundStyle(Amb.secondaryForeground)
                            .monospacedDigit()
                            .accessibilityIdentifier("home.briefing.day")

                        Button { move(day, by: 1) } label: {
                            Image(systemName: "chevron.right").font(.system(size: 11, weight: .medium))
                                .frame(width: 24, height: 24).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(day >= today ? Amb.faint : Amb.mutedForeground)
                        .disabled(day >= today)
                        .accessibilityLabel("Next day").accessibilityIdentifier("home.briefing.next")

                        if day != today {
                            Button("Today") { selectedDay = nil }
                                .buttonStyle(.plain).font(.amb(.caption).weight(.medium)).foregroundStyle(Amb.primaryText)
                                .padding(.leading, 4)
                        }

                        Button { Task { await current?.refresh() } } label: {
                            Image(systemName: "arrow.clockwise").font(.system(size: 11, weight: .medium))
                                .frame(width: 24, height: 24).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(Amb.mutedForeground)
                        .disabled(current?.loading != false)
                        .accessibilityLabel("Refresh briefing").accessibilityIdentifier("home.briefing.refresh")

                        Button { withAnimation(.snappy) { collapsed.toggle() } } label: {
                            Image(systemName: collapsed ? "chevron.down" : "chevron.up").font(.system(size: 11, weight: .medium))
                                .frame(width: 24, height: 24).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(Amb.mutedForeground)
                        .help(collapsed ? "Expand briefing" : "Collapse briefing")
                        .accessibilityLabel(collapsed ? "Expand briefing" : "Collapse briefing")
                        .accessibilityIdentifier("home.briefing.collapse")
                    }
                }

                if !collapsed {
                    if let current {
                        if current.loading {
                            line(current.snapshot == nil ? "Loading briefing…" : "Checking for the latest briefing…")
                        }
                        if let error = current.error {
                            line(error).accessibilityIdentifier("home.briefing.error")
                        }
                        if let saved {
                            if current.cached {
                                line("Saved copy · last verified \(stamp(saved.verifiedAt)). Refresh to check access and updates.")
                                    .accessibilityIdentifier("home.briefing.cached")
                            }
                            if let entry {
                                ForEach(Array(entry.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                                    Text(paragraph)
                                        .font(.amb(.subheadline))
                                        .foregroundStyle(Amb.foreground)
                                        .lineSpacing(3)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .accessibilityIdentifier("home.briefing.paragraph")
                                }
                            } else {
                                line(day == today
                                     ? (due ? "Today’s briefing has not been published yet." : "Morning briefing is due at 05:30 Perth.")
                                     : "No saved briefing for this day.")
                                    .accessibilityIdentifier("home.briefing.empty")
                                if day == today, let latest = saved.journal.entries.keys.filter({ $0 < today }).max() {
                                    Button("Latest saved briefing: \(GoalFormat.date(latest) ?? latest)") { selectedDay = latest }
                                        .buttonStyle(.plain)
                                        .font(.amb(.caption).weight(.semibold))
                                        .foregroundStyle(Amb.primaryText)
                                        .accessibilityIdentifier("home.briefing.stale")
                                }
                            }
                        } else if !current.loading, current.error == nil {
                            line("Your private briefing is not available yet.").accessibilityIdentifier("home.briefing.empty")
                        }
                    } else {
                        line(model.isUnlocked ? "Your private briefing is unavailable for this workspace." : "Unlock to read your private briefing.")
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Amb.deckBriefing, in: RoundedRectangle(cornerRadius: Amb.radiusPanel, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Amb.radiusPanel, style: .continuous).stroke(Amb.deckDivider, lineWidth: 1))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("home.briefing")
            .task(id: authorKey) { authors.observeDisplays(authorKey, model: model) }
            .task(id: "\(model.selectedWorkspaceBoundary?.id ?? "locked"):\(today):\(due)") {
                guard model.isUnlocked, let boundary = model.selectedWorkspaceBoundary, let sync = model.sync,
                      let connection = model.connection, workspace.id == model.selectedWorkspace?.id,
                      let service = try? sync.briefings(connection, workspace) else { briefing = nil; return }
                let state: BriefingModel
                if let existing = briefing, existing.boundary == boundary { state = existing } else {
                    state = BriefingModel(boundary: boundary, service: service, isCurrent: { [weak model] in model?.isUnlocked == true && model?.selectedWorkspaceBoundary == $0 })
                    briefing = state
                }
                if let store = model.store {
                    accessChanges.start(store: store, matches: { $0.table == .access }) { try await store.reader.state("local-content.epoch") }
                }
                await state.refresh()
            }
            .onChange(of: accessChanges.value) { _, _ in Task { await current?.reconcileLocalRemovals() } }
            .onDisappear { accessChanges.stop(); authors.stop() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await current?.refresh() } }
            }
        }
    }

    private func byline(author: String, generatedAt: String) -> String {
        guard let date = DailyBriefing.timestamp(generatedAt) else { return "from \(author)" }
        let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none
        return "from \(author) · \(f.string(from: date))"
    }

    private func move(_ day: String, by value: Int) {
        guard let date = DailyBriefing.dayDate(day), let next = DailyBriefing.calendar.date(byAdding: .day, value: value, to: date) else { return }
        selectedDay = min(DailyBriefing.day(next), DailyBriefing.day())
    }

    private func stamp(_ date: Date) -> String {
        let f = DateFormatter(); f.timeZone = DailyBriefing.calendar.timeZone
        f.dateStyle = .medium; f.timeStyle = .short; return f.string(from: date) + " Perth"
    }

    private func line(_ text: String) -> some View {
        Text(text).font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground)
    }
}

// MARK: - Activity Filter Popover

private struct DeckFilterPopover: View {
    @Binding var kinds: Set<DeckActivity.Kind>
    @Binding var history: Bool
    let counts: [DeckActivity.Kind: Int]
    let canSelect: Bool
    let select: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Show")
                .font(.amb(.caption).weight(.semibold))
                .foregroundStyle(Amb.mutedForeground)
                .padding(.horizontal, 10).padding(.top, 8)
            ForEach([DeckActivity.Kind.chat, .task, .document, .file], id: \.self) { kind in
                let on = kinds.contains(kind)
                Button {
                    if on { kinds.remove(kind) } else { kinds.insert(kind) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: on ? "checkmark" : "")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Amb.primaryText)
                            .frame(width: 14)
                        Image(systemName: icon(kind))
                            .font(.system(size: 12))
                            .foregroundStyle(Amb.mutedForeground)
                            .frame(width: 16)
                        Text(label(kind))
                            .font(.amb(.subheadline))
                            .foregroundStyle(Amb.foreground)
                        Spacer(minLength: 16)
                        if let count = counts[kind], count > 0 {
                            Text("\(count)")
                                .font(.amb(.caption))
                                .foregroundStyle(Amb.mutedForeground)
                                .monospacedDigit()
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(DeckInbox.toggleLabel(kind))
                .accessibilityValue(on ? "Shown" : "Hidden")
                .accessibilityAddTraits(on ? .isSelected : [])
                .accessibilityIdentifier("deck.inbox.type.\(kind.rawValue)")
            }
            Rectangle().fill(Amb.deckDivider).frame(height: 1).padding(.vertical, 4)
            Text("From")
                .font(.amb(.caption).weight(.semibold))
                .foregroundStyle(Amb.mutedForeground)
                .padding(.horizontal, 10)
            windowRow(title: "Last \(DeckActivity.windowDays) days", selected: !history, id: "deck.filter.window.5d") { history = false }
            windowRow(title: "All activity", selected: history, id: "deck.filter.window.all") { history = true }
            if canSelect {
                Divider()
                Button(action: select) {
                    HStack {
                        Text("Select")
                        Image(systemName: "square")
                        Spacer()
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("deck.filter.select")
            }
        }
        .padding(.bottom, 8)
        .frame(width: 220)
        .background(Amb.raised)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deck.filter.popover")
    }

    private func windowRow(title: String, selected: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: selected ? "checkmark" : "")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Amb.primaryText)
                    .frame(width: 14)
                Text(title).font(.amb(.subheadline)).foregroundStyle(Amb.foreground)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    private func icon(_ kind: DeckActivity.Kind) -> String {
        switch kind {
        case .chat: "bubble.left"
        case .task: "circle.lefthalf.filled"
        case .document: "doc.text"
        case .file: "paperclip"
        }
    }

    private func label(_ kind: DeckActivity.Kind) -> String {
        switch kind {
        case .chat: "Threads"
        case .task: "Tasks"
        case .document: "Docs"
        case .file: "Files"
        }
    }
}

// MARK: - Flat Chronological Activity Row

/// A profile update may change the preview of many conversations at once. Observe the
/// current display name here so the surrounding controls and menus stay intact.
private struct UnifiedActivityPreview: View {
    let item: DeckActivity.Item
    let snapshot: LiveQuery<DeckInboxSnapshot>

    var body: some View {
        let line = DeckActivity.updateLine(item)
        if item.kind == .chat, let sender = item.latestSenderNpub {
            let name = snapshot.value.people.person(sender).name
            if !name.isEmpty, name != "Unknown person" {
                return Text(verbatim: "\(name): \(line)")
            }
        }
        return Text(line)
    }
}

private struct UnifiedActivityRow: View, Equatable {
    // Only compare the display and action data used by this row. Callbacks read the retained
    // Deck's State at invocation. A different owner or location always installs fresh callbacks.
    struct Inputs: Equatable {
        let owner: ObjectIdentifier
        let location: String
        let clock: Int
        let dismissed, offersInbox: Bool
        let state: ViewStateRecord?
        let channel, agent: String?
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.inputs == rhs.inputs && lhs.item == rhs.item && lhs.workspace == rhs.workspace &&
        lhs.showChannelLabel == rhs.showChannelLabel && lhs.selected == rhs.selected && lhs.busy == rhs.busy
    }

    let inputs: Inputs
    let snapshot: LiveQuery<DeckInboxSnapshot>
    @Environment(AppModel.self) private var model
    let item: DeckActivity.Item
    let labels: [String: String]
    let workspace: WorkspaceRecord
    let actions: InboxCardActions
    let showChannelLabel: Bool
    let selected: Bool?
    let busy: Bool
    let toggle: () -> Void
    let onOpen: () -> Void
    @State private var hovered = false
    @State private var deleteSource: MessageRecord?

    var body: some View {
        #if DEBUG
        let _ = MacHangDiagnostics.shared.mark("deck.activity.body")
        #endif
        if let selected {
            Button(action: toggle) { rowContent(showActions: false) }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityLabel(item.title)
                .accessibilityValue(selected ? "Checked" : "Unchecked")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("deck.selection.row")
        } else {
            normalRow
        }
    }

    private var normalRow: some View {
        let done = actions.done(item)
        let markUnread = actions.markUnread(item)
        let source = DeckActivity.sourceLabel(item, channelLabels: labels)
        return rowContent(showActions: hovered)
            .onTapGesture { openItem() }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(source): \(item.title)\(item.isUnread ? ", unread" : "")\(item.isDismissed ? ", dismissed" : "")")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("deck.inbox.item")
            .accessibilityAction(named: Text("Open")) { openItem() }
            .modifier(UnifiedConditionalAccessibilityAction(enabled: done != nil, name: "Done with this update") { done?() })
            .modifier(UnifiedConditionalAccessibilityAction(enabled: markUnread != nil, name: "Mark unread") { markUnread?() })
            .contextMenu {
                Button("Open") { openItem() }
                if let done {
                    Button("Done with this update", systemImage: "checkmark") { done() }
                }
                if let type = pinType {
                    let pinned = model.pins.value.isPinned(type, item.recordId)
                    Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") {
                        model.setPinned(!pinned, type: type, id: item.recordId, in: workspace)
                    }
                }
                if let markUnread {
                    Button("Mark unread", systemImage: "envelope.badge") { markUnread() }
                }
                if item.isUnread, let state = actions.viewState(item) {
                    Button("Mark read", systemImage: "envelope.open") { model.markRead([state], in: workspace) }
                }
                if item.kind == .task, item.taskState == TaskState.review.rawValue {
                    Divider()
                    Button("Complete this task", systemImage: "checkmark.square") { markTaskDone() }
                }
                if item.kind == .chat, !item.isThread, let channel = item.channelId {
                    Divider()
                    Button("Delete message", systemImage: "trash", role: .destructive) {
                        Task {
                            do { deleteSource = try await model.legacyConversationForDeletion(messageId: item.recordId, channelId: channel, in: workspace) }
                            catch { model.notice = error.localizedDescription }
                        }
                    }
                }
            }
            .id("\(item.id)/\(item.isDismissed)")
            .sheet(item: $deleteSource) { source in
                LegacyDeleteConfirmSheet(source: source, workspace: workspace)
            }
    }

    private func rowContent(showActions: Bool) -> some View {
        let done = actions.done(item)
        let markUnread = actions.markUnread(item)
        return HStack(alignment: .top, spacing: 10) {
            if let selected {
                Image(systemName: selected ? "checkmark.square.fill" : "square")
                    .foregroundStyle(selected ? Amb.primary : Amb.mutedForeground)
                    .padding(.top, 3)
            }
            // Unread dot + lightweight type/status icon
            HStack(spacing: 6) {
                Circle()
                    .fill(item.isUnread ? Amb.primary : Color.clear)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                rowIcon
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
            }
            .padding(.top, 3)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 8) {
                    Text(item.title)
                        .font(.amb(.subheadline).weight(item.isUnread ? .semibold : .medium))
                        .foregroundStyle(Amb.foreground)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if showActions {
                        hoverActions(done: done, markUnread: markUnread)
                    } else {
                        Text(ChatTime.label(item.activityAt))
                            .font(.amb(.caption))
                            .foregroundStyle(Amb.mutedForeground)
                            .monospacedDigit()
                    }
                }

                UnifiedActivityPreview(item: item, snapshot: snapshot)
                    .font(.amb(.subheadline))
                    .foregroundStyle(Amb.secondaryForeground)
                    .lineLimit(1)

                metaLine
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovered ? Amb.hoverFill : Color.clear,
                    in: RoundedRectangle(cornerRadius: Amb.radiusControl + 2, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }

    @ViewBuilder
    private var rowIcon: some View {
        switch item.kind {
        case .chat:
            Image(systemName: "bubble.left")
                .font(.system(size: 13))
                .foregroundStyle(Amb.mutedForeground)
        case .task:
            let state = item.taskState.flatMap(TaskState.init(rawValue:)) ?? .new
            Image(systemName: taskIcon(state))
                .font(.system(size: 13))
                .foregroundStyle(Amb.taskStatus(state.rawValue))
        case .document:
            Image(systemName: "doc.text")
                .font(.system(size: 13))
                .foregroundStyle(Amb.mutedForeground)
        case .file:
            Image(systemName: "paperclip")
                .font(.system(size: 13))
                .foregroundStyle(Amb.mutedForeground)
        }
    }

    private func taskIcon(_ state: TaskState) -> String {
        switch state {
        case .inProgress: "circle.lefthalf.filled"
        case .review: "circle.inset.filled"
        case .done: "checkmark.circle.fill"
        default: "circle"
        }
    }

    @ViewBuilder
    private var metaLine: some View {
        HStack(spacing: 6) {
            if showChannelLabel, let channelId = item.channelId {
                let name = labels[channelId].map { "# \($0)" } ?? DeckActivity.unavailableSource
                Text(name)
                    .font(.amb(.caption).weight(.medium))
                    .foregroundStyle(Amb.secondaryForeground)
            }
            switch item.kind {
            case .chat:
                if item.replyCount > 0 {
                    if showChannelLabel { dot }
                    Text("\(item.replyCount) \(item.replyCount == 1 ? "reply" : "replies")")
                } else if !item.isThread {
                    if showChannelLabel { dot }
                    Text("Channel post")
                } else {
                    if showChannelLabel { dot }
                    Text("Thread")
                }
            case .task:
                if showChannelLabel { dot }
                Text("Task · \(item.subtitle)")
            case .document:
                if showChannelLabel { dot }
                Text("Document")
            case .file:
                if showChannelLabel { dot }
                Text("File")
            }
            if let until = item.workingUntil {
                dot
                UnifiedWorkingLabel(until: until, agentName: inputs.agent)
            }
            Spacer(minLength: 0)
        }
        .font(.amb(.caption))
        .foregroundStyle(Amb.mutedForeground)
        .lineLimit(1)
    }

    private var dot: some View { Text("·").foregroundStyle(Amb.faint).accessibilityHidden(true) }

    @ViewBuilder
    private func hoverActions(done: (() -> Void)?, markUnread: (() -> Void)?) -> some View {
        HStack(spacing: 4) {
            if let done {
                pillAction(title: "Done", symbol: "checkmark", help: "Done with this update", id: "deck.inbox.dismiss", action: done)
            }
            if let type = pinType {
                let pinned = model.pins.value.isPinned(type, item.recordId)
                pillAction(title: pinned ? "Unpin" : "Pin", symbol: nil, help: pinned ? "Unpin" : "Pin", id: "deck.pin") {
                    model.setPinned(!pinned, type: type, id: item.recordId, in: workspace)
                }
            }
            if let markUnread {
                pillAction(title: "Mark unread", symbol: nil, help: "Mark unread", id: "deck.inbox.unread", action: markUnread)
            }
            if item.kind == .task, item.taskState == TaskState.review.rawValue, item.isUnread {
                pillAction(title: "Complete task", symbol: "checkmark.square", help: "Complete this task", id: "deck.inbox.done", action: markTaskDone)
            }
        }
    }

    private func pillAction(title: String, symbol: String?, help: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if let symbol { Image(systemName: symbol).font(.system(size: 10, weight: .semibold)) }
                Text(title).font(.amb(.caption2).weight(.medium))
            }
            .foregroundStyle(Amb.foreground)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Amb.selectedFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(Amb.borderStrong, lineWidth: 0.7))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityIdentifier(id)
    }

    private var pinType: PinRecord.ResourceType? {
        switch item.kind {
        case .chat: item.isThread ? .thread : nil
        case .task: .task
        case .document: .document
        case .file: .file
        }
    }

    private func openItem() {
        onOpen()
        if item.kind == .chat {
            if item.isThread, let channel = item.channelId {
                model.focusThread(ThreadFocus(workspaceId: workspace.id, channelId: channel, threadId: item.recordId))
            } else if let channel = item.channelId {
                model.openLegacyConversation(messageId: item.recordId, channelId: channel, in: workspace)
            }
            return
        }
        let w = workspace.id
        switch item.kind {
        case .task: model.followLink(.task(workspaceId: w, taskId: item.recordId))
        case .document: model.followLink(.doc(workspaceId: w, docId: item.recordId))
        case .file: model.followLink(.file(workspaceId: w, fileId: item.recordId))
        case .chat: break
        }
    }

    private func markTaskDone() {
        model.submit(WriteIntent(kind: .taskState, targetId: item.recordId, payload: ["state": TaskState.done.rawValue]), in: workspace)
        if let state = actions.viewState(item) { model.markRead([state], in: workspace) }
    }
}

private struct UnifiedConditionalAccessibilityAction: ViewModifier {
    let enabled: Bool
    let name: String
    let action: () -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.accessibilityAction(named: Text(name), action) } else { content }
    }
}

private struct UnifiedWorkingLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    let until: Date
    let agentName: String?

    var body: some View {
        let _ = scenePhase
        let origin = model.connection.flatMap { try? TowerOrigin($0.origin).description }
        let local = ServerClock.shared.local(until, origin: origin)
        TimelineView(.explicit([local])) { _ in
            if ServerClock.shared.now(origin: origin) < until {
                let text = agentName.flatMap { !$0.isEmpty && $0 != "Unknown person" ? "\($0) is working" : nil } ?? "Agent working"
                HStack(spacing: 3) {
                    Image(systemName: "sparkle").font(.system(size: 9))
                    Text(text)
                }
                .foregroundStyle(Amb.primaryText)
                .accessibilityIdentifier("deck.inbox.working")
            }
        }
    }
}

private struct LegacyDeleteConfirmSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let source: MessageRecord
    let workspace: WorkspaceRecord
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Delete message?").font(.headline)
            Text("This removes the message from the shared channel.").font(.subheadline)
            ScrollView { Text(source.body.isEmpty ? "[No text]" : source.body).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            if let error { Text(error).foregroundStyle(Amb.destructive).accessibilityIdentifier("deck.inbox.deleteLegacy.error") }
            HStack {
                Button("Cancel") { dismiss() }.disabled(saving)
                Spacer()
                Button("Delete", role: .destructive) {
                    saving = true
                    Task {
                        do { try await model.deleteLegacyConversation(source, in: workspace); dismiss() }
                        catch { self.error = error.localizedDescription; saving = false }
                    }
                }
                .disabled(saving)
                .accessibilityIdentifier("deck.inbox.deleteLegacy.confirm")
            }
        }
        .padding(20).frame(minWidth: 320, minHeight: 280)
    }
}

// MARK: - Supporting Section: Goals (Workspace Deck)

private enum UnifiedGoalFocus { static let count = 3; static let shown = 4 }

private struct UnifiedGoalsSection: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    @State private var creating = false
    @State private var message: String?
    @State private var showAll = false

    var body: some View {
        let goals = model.goalsModel(for: workspace)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Goals")
                    .font(.amb(.subheadline).weight(.semibold))
                    .foregroundStyle(Amb.foreground)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if let goals, case .ready = goals.space {
                    Button { creating = true } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "plus").font(.system(size: 10, weight: .semibold))
                            Text("New goal").font(.amb(.caption).weight(.medium))
                        }
                        .foregroundStyle(Amb.foreground)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Amb.muted, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("home.goals.new")
                }
                Button("All goals") { model.push(.goals(workspaceId: workspace.id), in: .deck) }
                    .buttonStyle(.plain)
                    .font(.amb(.caption))
                    .foregroundStyle(Amb.mutedForeground)
                    .accessibilityIdentifier("home.goals.all")
            }
            if let message { Notice(tone: .warning, text: message).accessibilityIdentifier("home.goals.message") }
            if let goals { content(goals) } else { note("Open a connected workspace to use goals.") }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home.goals")
        .sheet(isPresented: $creating) {
            if let goals { GoalFormSheet(goals: goals, existing: nil) }
        }
    }

    @ViewBuilder private func content(_ goals: GoalsModel) -> some View {
        switch goals.space {
        case nil:
            note(goals.error ?? "Loading goals…")
        case .unsafe(let reason):
            note("Goals are not available: \(reason)")
        case .needsSetup:
            HStack {
                note("Set up goals to keep track of what matters.")
                Button("Set up goals") { model.push(.goals(workspaceId: workspace.id), in: .deck) }
                    .buttonStyle(.plain).font(.amb(.caption).weight(.semibold)).foregroundStyle(Amb.primaryText)
                    .accessibilityIdentifier("home.goals.setup")
            }
        case .ready:
            let active = GoalFocus.order(goals.goals.filter { $0.goal.status == .active })
            if active.isEmpty {
                note("No active goals yet.")
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(active.prefix(showAll ? active.count : UnifiedGoalFocus.shown).enumerated()), id: \.element.id) { index, doc in
                        UnifiedGoalRow(
                            doc: doc,
                            index: index,
                            count: active.count,
                            busy: goals.moving,
                            inFocus: index < UnifiedGoalFocus.count,
                            open: { model.push(.goal(workspaceId: workspace.id, fileId: doc.id), in: .deck) },
                            move: { target in Task { message = await goals.move(doc.id, toIndex: target) } }
                        )
                        .draggable(doc.id)
                        .dropDestination(for: String.self) { ids, _ in
                            guard let id = ids.first, id != doc.id, active.contains(where: { $0.id == id }) else { return false }
                            Task { message = await goals.move(id, toIndex: index) }
                            return true
                        }
                        Rectangle().fill(Amb.deckDivider).frame(height: 1)
                    }
                }
                if active.count > UnifiedGoalFocus.shown {
                    Button(showAll ? "Show fewer goals" : "Show all \(active.count) goals") { showAll.toggle() }
                        .buttonStyle(.plain)
                        .font(.amb(.caption))
                        .foregroundStyle(Amb.primaryText)
                        .padding(.top, 4)
                        .accessibilityIdentifier("home.goals.showAll")
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct UnifiedGoalRow: View {
    let doc: GoalDocument
    let index: Int
    let count: Int
    let busy: Bool
    let inFocus: Bool
    let open: () -> Void
    let move: (Int) -> Void
    @State private var hovered = false

    private var actions: [NativeMessageAction] {
        var items: [NativeMessageAction] = []
        if index > 0 {
            items.append(NativeMessageAction("Move to top", "arrow.up.to.line") { move(0) })
            items.append(NativeMessageAction("Move up", "arrow.up") { move(index - 1) })
        }
        if index < count - 1 { items.append(NativeMessageAction("Move down", "arrow.down") { move(index + 1) }) }
        return items
    }

    var body: some View {
        let goal = doc.goal
        let overdue = GoalFormat.isOverdue(goal.targetDate)
        Button(action: open) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: 8) {
                    Text(goal.name)
                        .font(.amb(.subheadline).weight(.semibold))
                        .foregroundStyle(Amb.foreground)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    CompactGoalDots(goal: goal)
                }
                HStack(spacing: 4) {
                    Text(GoalFormat.compactProgress(goal))
                        .foregroundStyle(Amb.mutedForeground)
                    if let target = GoalFormat.short(goal.targetDate) {
                        Text("·").foregroundStyle(Amb.faint)
                        Text(overdue ? "target passed \(target)" : "due \(target)")
                            .foregroundStyle(overdue ? Amb.warning : Amb.mutedForeground)
                    }
                    Spacer(minLength: 0)
                }
                .font(.amb(.caption))
                .lineLimit(1)
            }
            .padding(.horizontal, 6).padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovered ? Amb.hoverFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(inFocus ? 1 : 0.65)
        .onHover { hovered = $0 }
        .accessibilityLabel("\(goal.name). \(GoalFormat.progress(goal))\(inFocus ? "" : ". Out of focus")")
        .accessibilityHint("Opens the goal")
        .accessibilityIdentifier("home.goal")
        .accessibilityActions {
            ForEach(actions.indices, id: \.self) { i in Button(actions[i].title) { actions[i].perform?() } }
        }
        .contextMenu {
            ForEach(actions.indices, id: \.self) { i in Button(actions[i].title) { actions[i].perform?() } }
        }
    }
}

private struct CompactGoalDots: View {
    let goal: Goal
    private static let shown = 6
    var body: some View {
        let checkpoints = goal.checkpoints
        if !checkpoints.isEmpty {
            HStack(spacing: 3) {
                ForEach(Array(checkpoints.prefix(Self.shown).enumerated()), id: \.element.id) { _, cp in
                    Circle()
                        .fill(cp.reached ? Amb.primary : Color.clear)
                        .overlay(Circle().stroke(cp.reached ? Amb.primary : Amb.mutedForeground.opacity(0.6), lineWidth: 1.2))
                        .frame(width: 6, height: 6)
                }
            }
            .accessibilityHidden(true)
        }
    }
}

// MARK: - Supporting Section: Pinned (Workspace & Channel)

private struct UnifiedPinnedSection: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let context: WorkContext
    @State private var editing = false
    @State private var draggedPin: PinnedItem?

    private var isChannelScoped: Bool { context != .home }

    private var filteredItems: [PinnedItem] {
        let snapshot = model.pins.value
        let active = snapshot.items.filter { snapshot.isPinned($0.pin.resourceType, $0.pin.resourceId) }
        guard isChannelScoped else { return active }
        return active.filter { item in
            if let channelId = context.channelId {
                return item.channelId == channelId && item.pin.resourceType != .channel
            }
            if let scopeId = context.scopeId {
                return item.scopeId == scopeId
            }
            return true
        }
    }

    var body: some View {
        let items = filteredItems
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(isChannelScoped ? "Pinned here" : "Pinned")
                    .font(.amb(.subheadline).weight(.semibold))
                    .foregroundStyle(Amb.foreground)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if !items.isEmpty {
                    Button(editing ? "Done" : "Edit") { editing.toggle() }
                        .buttonStyle(.plain)
                        .font(.amb(.caption))
                        .foregroundStyle(editing ? Amb.primaryText : Amb.mutedForeground)
                        .accessibilityIdentifier("deck.pinned.edit")
                }
            }

            if items.isEmpty {
                Text(isChannelScoped ? "No pinned items in this channel." : "Pin channels, threads, tasks or docs for quick access.")
                    .font(.amb(.caption))
                    .foregroundStyle(Amb.mutedForeground)
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("deck.pinned.empty")
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { item in
                        UnifiedPinnedRow(item: item, workspace: workspace, editing: editing) {
                            open(item)
                        } onUnpin: {
                            model.setPinned(false, type: item.pin.resourceType, id: item.pin.resourceId, in: workspace)
                        }
                        .onDrag {
                            draggedPin = item
                            return NSItemProvider(object: item.id as NSString)
                        }
                        .dropDestination(for: String.self) { _, _ in
                            guard let drag = draggedPin, drag.id != item.id else { return false }
                            draggedPin = nil
                            model.movePin(drag, before: item, in: workspace)
                            return true
                        }
                        Rectangle().fill(Amb.deckDivider).frame(height: 1)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deck.pinned")
    }

    private func open(_ item: PinnedItem) {
        let w = workspace.id, id = item.pin.resourceId
        switch item.pin.resourceType {
        case .channel:
            if let scope = model.navigation.value.channel(id)?.scopeId {
                model.chooseInSidebar(WorkContext(scopeId: scope, channelId: id))
            } else {
                model.openInChat(channelId: id)
            }
        case .thread:
            model.focusThread(ThreadFocus(workspaceId: w, channelId: item.channelId, threadId: id))
        case .task:
            model.followLink(.task(workspaceId: w, taskId: id))
        case .document:
            model.followLink(.doc(workspaceId: w, docId: id))
        case .file:
            model.followLink(.file(workspaceId: w, fileId: id))
        }
    }
}

private struct UnifiedPinnedRow: View {
    let item: PinnedItem
    let workspace: WorkspaceRecord
    let editing: Bool
    let onOpen: () -> Void
    let onUnpin: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpen) {
                HStack(spacing: 8) {
                    Image(systemName: icon(item.pin.resourceType))
                        .font(.system(size: 12))
                        .foregroundStyle(Amb.mutedForeground)
                        .frame(width: 16)
                    Text(item.title ?? "Unavailable")
                        .font(.amb(.subheadline))
                        .foregroundStyle(item.title == nil ? Amb.mutedForeground : Amb.foreground)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if !editing {
                        Text(typeLabel(item.pin.resourceType))
                            .font(.amb(.caption))
                            .foregroundStyle(Amb.mutedForeground)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(typeLabel(item.pin.resourceType)): \(item.title ?? "Unavailable")")
            .accessibilityIdentifier("deck.pinned.\(item.title ?? item.pin.resourceId)")

            if editing {
                Button(action: onUnpin) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Amb.mutedForeground)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Unpin")
                .accessibilityLabel("Unpin \(item.title ?? typeLabel(item.pin.resourceType))")
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 8)
        .background(hovered ? Amb.hoverFill : Color.clear,
                    in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Open") { onOpen() }
            Button("Unpin", systemImage: "pin.slash") { onUnpin() }
        }
    }

    private func icon(_ type: PinRecord.ResourceType) -> String {
        switch type {
        case .channel: "number"
        case .thread: "bubble.left"
        case .task: "checklist"
        case .document: "doc.text"
        case .file: "paperclip"
        }
    }

    private func typeLabel(_ type: PinRecord.ResourceType) -> String {
        switch type {
        case .channel: "Channel"
        case .thread: "Thread"
        case .task: "Task"
        case .document: "Doc"
        case .file: "File"
        }
    }
}

// MARK: - Supporting Section: In Progress (Strictly `in_progress`, Max 5 + View All → Kanban)

private struct UnifiedInProgressSection: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let context: WorkContext
    let summary: DeckActivity.InProgressSummary
    let people: PeopleDirectory

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("In progress")
                    .font(.amb(.subheadline).weight(.semibold))
                    .foregroundStyle(Amb.foreground)
                    .accessibilityAddTraits(.isHeader)
                Text("\(summary.totalCount)")
                    .font(.amb(.caption).weight(.medium))
                    .foregroundStyle(Amb.mutedForeground)
                    .monospacedDigit()
                    .accessibilityIdentifier("deck.inProgress.count")
                Spacer(minLength: 4)
                Button {
                    model.openTasksBoard(in: context)
                } label: {
                    HStack(spacing: 3) {
                        Text("View all")
                        Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold))
                    }
                    .font(.amb(.caption))
                    .foregroundStyle(Amb.mutedForeground)
                }
                .buttonStyle(.plain)
                .help("Open full Kanban board")
                .accessibilityLabel("View all tasks on Kanban board")
                .accessibilityIdentifier("deck.inProgress.viewAll")
            }

            if summary.visible.isEmpty {
                Text("No tasks currently in progress.")
                    .font(.amb(.caption))
                    .foregroundStyle(Amb.mutedForeground)
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("deck.inProgress.empty")
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(summary.visible) { task in
                        UnifiedInProgressRow(task: task, workspace: workspace, people: people)
                        Rectangle().fill(Amb.deckDivider).frame(height: 1)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deck.inProgress")
    }
}

private struct UnifiedInProgressRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    let task: DeckActivity.InProgressTask
    let workspace: WorkspaceRecord
    let people: PeopleDirectory
    @State private var hovered = false

    var body: some View {
        let _ = scenePhase
        let origin = model.connection.flatMap { try? TowerOrigin($0.origin).description }
        let serverNow = ServerClock.shared.now(origin: origin)
        let activeAgent = task.isAgentWorking(at: serverNow)
        let actorNpub = activeAgent ? (task.workingAgentNpub ?? task.assigneeNpub) : task.assigneeNpub
        let person = actorNpub.map { people.person($0) }

        Button {
            model.followLink(.task(workspaceId: workspace.id, taskId: task.id))
        } label: {
            HStack(spacing: 8) {
                if let person {
                    PersonAvatar(person: person, size: 18)
                        .overlay(alignment: .bottomTrailing) {
                            if activeAgent {
                                Circle().fill(Amb.primary).frame(width: 6, height: 6)
                                    .overlay(Circle().stroke(Amb.deckPage, lineWidth: 1))
                            }
                        }
                } else {
                    Image(systemName: "circle.lefthalf.filled")
                        .font(.system(size: 13))
                        .foregroundStyle(Amb.taskStatus(TaskState.inProgress.rawValue))
                        .frame(width: 18)
                }

                Text(task.title)
                    .font(.amb(.subheadline))
                    .foregroundStyle(Amb.foreground)
                    .lineLimit(1)

                Spacer(minLength: 6)

                HStack(spacing: 4) {
                    if let name = person?.name, !name.isEmpty, name != "Unknown person" {
                        Text(name.split(separator: " ").first.map(String.init) ?? name)
                            .foregroundStyle(activeAgent ? Amb.primaryText : Amb.mutedForeground)
                        Text("·").foregroundStyle(Amb.faint)
                    }
                    Text(activeAgent ? "now" : ChatTime.label(task.activityAt))
                        .foregroundStyle(activeAgent ? Amb.primaryText : Amb.mutedForeground)
                        .monospacedDigit()
                }
                .font(.amb(.caption))
                .lineLimit(1)
            }
            .padding(.horizontal, 6).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovered ? Amb.hoverFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel("\(task.title)\(activeAgent ? ", agent working" : ", in progress")")
        .accessibilityIdentifier("deck.inProgress.row")
    }
}

// MARK: - Supporting Section: Canvases (When Workspace Canvas Feature Is Enabled)

private struct UnifiedCanvasesSection: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore
    @State private var canvases = LiveQuery<[CanvasRecord]>(initial: [])

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Canvases")
                    .font(.amb(.subheadline).weight(.semibold))
                    .foregroundStyle(Amb.foreground)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                NewCanvasButton(workspace: workspace)
            }
            if canvases.value.isEmpty {
                if canvases.loaded {
                    Text("No canvases yet.").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(canvases.value.prefix(5)) { canvas in
                        CanvasRouteLink(workspaceId: workspace.id, canvasId: canvas.id) {
                            HStack(spacing: 8) {
                                Image(systemName: "rectangle.3.group").font(.system(size: 12)).foregroundStyle(Amb.mutedForeground).frame(width: 16)
                                Text(canvas.title).font(.amb(.subheadline)).foregroundStyle(Amb.foreground).lineLimit(1)
                                Spacer(minLength: 6)
                                Text("Canvas").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                            }
                            .padding(.horizontal, 6).padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("canvas.\(canvas.title)")
                        Rectangle().fill(Amb.deckDivider).frame(height: 1)
                    }
                }
            }
        }
        .task(id: workspace.id) {
            let w = workspace.id, store = store
            canvases.start(store: store, matches: { $0.workspaceId == w && $0.table == .canvases }) {
                try await store.reader.canvases(workspaceId: w)
            }
            model.openCanvases(workspace)
        }
    }
}
#endif
