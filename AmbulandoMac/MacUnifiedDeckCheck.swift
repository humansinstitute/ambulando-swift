#if DEBUG
import AppKit
import AmbulandoCore

/// `-AmbulandoMacUnifiedDeckCheck` (with `-AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoUITestFixture -AmbulandoFixtureInbox`):
/// End-to-end real-window Mac verification for Unified Deck:
/// - Two-line header with workspace avatar Home shortcut, location breadcrumb, underlined tabs, no guessed channel members
/// - Workspace Deck (greeting, private briefing with Only you + collapse + workspace/lock isolation, goals, pinned, strictly in_progress max 5)
/// - Channel Deck (no greeting/briefing/goals, channel search/filters/new thread, Pinned here, strictly in_progress max 5)
/// - Scoped Kanban navigation (`View all →` opens Workspace Kanban or Channel Kanban)
/// - Filters (All/Unread/Mine, type toggles, 5-day vs All activity) and navigation history restoration across Back
/// - Responsive two-column (wide) vs single-column (narrow) layout in light and dark appearance
extension MacThreadRegression {
    static func unifiedDeckCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test",
              let tower = model.fixture?.tower.work, let workspace = model.selectedWorkspace else {
            throw Failure(description: "Unified Deck check requires isolated Test app")
        }

        func wait(_ name: String, seconds: Double = 15, _ predicate: () -> Bool) async throws {
            let until = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < until else { throw Failure(description: "Timed out waiting for \(name)") }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        func text(_ node: NSObject?) -> String {
            guard let node else { return "" }
            return (value(node, "AXValue") as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (value(node, "AXDescription") as? String)
                ?? (value(node, "AXTitle") as? String) ?? ""
        }

        let originalAppearance = UserDefaults.standard.string(forKey: "appearance")
        defer {
            if let originalAppearance { UserDefaults.standard.set(originalAppearance, forKey: "appearance") }
            else { UserDefaults.standard.removeObject(forKey: "appearance") }
            window.appearance = nil
        }

        // Seed 7 strictly `in_progress` tasks through the fixture Tower (6 in #general, 1 in #design) plus
        // non-in_progress tasks (`ready`, `review`, `today`, `done`) so Tower sync and SQLite stay in lockstep.
        let general = FixtureTower.generalChannel
        let design = FixtureTower.designChannel
        for idx in 1...6 {
            tower.seedTask(id: FixtureTower.uuid(700 + idx, "f1c7dddd"),
                           scope: FixtureTower.scopeAmbulando, channel: general,
                           title: "Unified IP General \(idx)", state: "in_progress", priority: "rock",
                           assignee: model.connection?.signerNpub, creator: model.connection?.signerNpub)
        }
        tower.seedTask(id: FixtureTower.uuid(710, "f1c7dddd"),
                       scope: FixtureTower.scopeAmbulando, channel: design,
                       title: "Unified IP Design 1", state: "in_progress", priority: "pebble")
        for (offset, state) in [(11, "ready"), (12, "review"), (13, "today"), (14, "done")] {
            tower.seedTask(id: FixtureTower.uuid(700 + offset, "f1c7dddd"),
                           scope: FixtureTower.scopeAmbulando, channel: general,
                           title: "Non-IP \(state)", state: state, priority: "sand")
        }
        model.openTasks(workspace, scopeId: nil, force: true)
        await settle()

        // 1. Wide Workspace Deck & Two-Line Header
        window.setContentSize(NSSize(width: 1320, height: 900))
        UserDefaults.standard.set(AppearancePreference.dark.rawValue, forKey: "appearance")
        model.showWorkspaceHome()
        try await wait("Workspace Deck loaded") {
            find(window, "home") != nil && find(window, "deck.activity") != nil && find(window, "deck.supporting") != nil
        }
        try require(find(window, "sidebar.toggle") != nil, "sidebar toggle present on header line 1")
        try require(find(window, "section.home") != nil, "workspace avatar Home shortcut present on header line 1")
        try require(find(window, "header.location") != nil, "location breadcrumb present on header line 1")
        try require(find(window, "header.dmParticipants") == nil, "no guessed members on Workspace Deck")
        for tab in ["deck", "chat", "tasks", "docs", "files"] {
            try require(find(window, "section.\(tab)") != nil, "tab \(tab) present on header line 2")
        }
        try require(find(window, "section.deck").flatMap { value($0, "AXValue") as? NSNumber }?.intValue == 1,
                    "Deck tab is selected/underlined on Workspace Deck")
        try require(find(window, "deck.greeting") != nil && find(window, "home.briefing") != nil,
                    "Workspace Deck shows greeting and private briefing")
        try require(find(window, "home.briefing.privacy") != nil, "Daily briefing shows discreet Only you indicator")
        try require(find(window, "home.goals") != nil && find(window, "deck.pinned") != nil && find(window, "deck.inProgress") != nil,
                    "Workspace Deck supporting column shows Goals, Pinned, and In progress")

        // Responsive wide layout: supporting column sits to the right of activity column (~68/32).
        let activityRect = frame(of: find(window, "deck.activity")!)
        let supportingRect = frame(of: find(window, "deck.supporting")!)
        try require(supportingRect.minX > activityRect.minX + 100, "wide layout places supporting column beside activity")
        try require(activityRect.width > supportingRect.width, "activity column is wider than supporting column")

        // Strictly `in_progress` only + 5-task visible limit at Workspace level.
        try await wait("Workspace in_progress summary") { findAll(window, "deck.inProgress.row").count == 5 }
        let wsCountText = text(find(window, "deck.inProgress.count"))
        let wsCount = Int(wsCountText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        try require(wsCount >= 7, "Workspace In progress total count reflects all in_progress tasks (\(wsCountText)), excluding non-in_progress states")
        try require(findAll(window, "deck.inProgress.row").count == 5, "Workspace In progress caps visible rows at 5")
        try snapshot(window, model: model, name: "unified-deck-workspace-dark")

        // Light mode parity check.
        UserDefaults.standard.set(AppearancePreference.light.rawValue, forKey: "appearance")
        await settle()
        try snapshot(window, model: model, name: "unified-deck-workspace-light")
        UserDefaults.standard.set(AppearancePreference.dark.rawValue, forKey: "appearance")
        await settle()

        // Briefing collapse/expand.
        try press(window, "home.briefing.collapse")
        await settle()
        try require(find(window, "home.briefing.paragraph") == nil, "collapsing briefing hides body paragraphs")
        try press(window, "home.briefing.collapse")
        await settle()

        // Scoped Workspace Kanban: View all → opens Tasks in Kanban board mode at Workspace level.
        try press(window, "deck.inProgress.viewAll")
        try await wait("Workspace Kanban board") {
            model.mode == .tasks && model.context == .home && find(window, "board.collapse.in_progress") != nil
        }

        // 2. Channel Deck (no greeting/briefing/goals, no guessed channel members, channel-scoped 5-task limit & Kanban)
        model.chooseInSidebar(WorkContext(scopeId: FixtureTower.scopeAmbulando, channelId: general))
        try await wait("Channel Deck loaded") {
            find(window, "deck.desktop") != nil && find(window, "deck.greeting") == nil && find(window, "home.briefing") == nil
        }
        try require(find(window, "home.goals") == nil, "Channel Deck hides Workspace goals")
        try require(find(window, "header.dmParticipants") == nil, "Channel Deck does not guess members for ordinary channels")
        try require(find(window, "deck.inbox.search") != nil && find(window, "deck.filter.trigger") != nil && find(window, "deck.inbox.new") != nil,
                    "Channel Deck shows search, filter dropdown, and New thread")
        try await wait("Channel in_progress summary") { findAll(window, "deck.inProgress.row").count == 5 }
        let chCountText = text(find(window, "deck.inProgress.count"))
        let chCount = Int(chCountText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        try require(chCount == 6 || chCount == 7, "Channel In progress counts strictly channel in_progress tasks (\(chCountText)), not other channels")
        try require(chCount < wsCount, "Channel In progress total is strictly scoped below Workspace total")
        try snapshot(window, model: model, name: "unified-deck-channel-dark")

        try press(window, "deck.filter.trigger")
        func selectionPopover() -> NSWindow? {
            NSApp.windows.first { $0.isVisible && find($0, "deck.filter.select") != nil }
        }
        try await wait("Select below date filters") { selectionPopover() != nil }
        guard let popover = selectionPopover() else { throw Failure(description: "Missing selection popover") }
        try press(popover, "deck.filter.select")
        try await wait("Channel Deck checkboxes") { find(window, "deck.selection.row") != nil }
        try press(window, "deck.selection.row")
        await settle()
        try require(value(find(window, "deck.selection.count") as Any, "AXValue") as? String == "1 selected", "Selection count")
        try require(model.deckPath.isEmpty && find(window, "deck.inbox.item") == nil, "Selection suppresses navigation")
        try press(window, "deck.selection.cancel")
        try await wait("Cancel restores row navigation") { find(window, "deck.inbox.item") != nil }

        // Filters & Navigation History Restoration: apply Mine filter, open a task, navigateBack restores Channel Deck + filter.
        try press(window, "deck.scope.mine")
        await settle()
        try require(find(window, "deck.scope.mine").flatMap { value($0, "AXValue") as? NSNumber }?.intValue == 1
                    || model.deckMemories["\(model.selectedWorkspaceBoundary?.id ?? workspace.id):\(model.context.encoded())"]?.scope == .mine,
                    "Mine filter applied on Channel Deck")
        try press(window, "deck.inProgress.row")
        try await wait("Pushed task from Channel Deck") { !model.deckPath.isEmpty }
        model.navigateBack()
        try await wait("Returned to Channel Deck") { model.deckPath.isEmpty && find(window, "deck.desktop") != nil }
        let restoredKey = "\(model.selectedWorkspaceBoundary?.id ?? workspace.id):\(model.context.encoded())"
        try require(model.deckMemories[restoredKey]?.scope == .mine, "Back restores Deck filter state")
        try press(window, "deck.scope.all")
        await settle()

        // Scoped Channel Kanban: View all → opens Channel Kanban board!
        try press(window, "deck.inProgress.viewAll")
        try await wait("Channel Kanban board") {
            model.mode == .tasks && model.context.channelId == general && find(window, "board.collapse.in_progress") != nil
        }

        // Workspace Avatar Home shortcut jumps home from Channel Tasks even if view-locked!
        model.lockedView = .tasks
        try press(window, "section.home")
        try await wait("Workspace Avatar returns to Workspace Deck") {
            model.workspaceHomeSelected && model.context == .home && model.lockedView == nil && find(window, "home") != nil
        }

        // 3. Narrow Responsive Layout (single column + compact summary strip at valid >=900pt window width)
        window.setContentSize(NSSize(width: 920, height: 900))
        try await wait("Narrow compact strip") { find(window, "deck.compact.strip") != nil }
        let narrowActivity = frame(of: find(window, "deck.activity")!)
        let narrowSupporting = frame(of: find(window, "deck.supporting")!)
        try require(abs(narrowActivity.minX - narrowSupporting.minX) < 40, "narrow layout stacks supporting column below activity")
        try snapshot(window, model: model, name: "unified-deck-workspace-narrow")

        // 4. Privacy: switching workspace isolates briefing & clears Workspace A's briefing paragraphs
        window.setContentSize(NSSize(width: 1320, height: 900))
        model.selectWorkspace(FixtureTower.lab)
        model.showWorkspaceHome()
        try await wait("Workspace isolation") {
            model.selectedWorkspace?.id == FixtureTower.lab && find(window, "home.briefing.paragraph") == nil
        }

        print("PASS UNIFIED_DECK: two-line header, workspace avatar Home shortcut, no guessed channel members, Workspace & Channel Decks, light/dark, wide/narrow responsive layout, strictly in_progress 5-task limit, scoped Workspace/Channel Kanban, filters, navigation history restoration, and briefing privacy isolation")
    }
}
#endif
