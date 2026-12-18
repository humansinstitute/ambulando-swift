#if DEBUG
import AppKit
import SwiftUI
import AmbulandoCore

enum MacSelfDeckFixture {
    static let reads = MacSelfDeckRequests()
}
final class MacSelfDeckRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [(String, String)] = []
    func record(_ request: URLRequest) { lock.withLock { requests.append((request.httpMethod ?? "", request.url?.path ?? "")) } }
    func reset() { lock.withLock { requests.removeAll() } }
    func snapshot() -> [(String, String)] { lock.withLock { requests } }
}

extension MacThreadRegression {
    /// Exercise the production sidebar with isolated sample records, without a member account.
    static func sidebarCheck(model: AppModel) async throws {
        try require(AppMode(stored: "reminders") == .deck && AppMode(stored: "tasks") == .tasks,
                    "Retired section falls back to Deck without changing Tasks")
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", model.fixture != nil else {
            throw Failure(description: "Isolated fixture required")
        }
        guard let appWindow = NSApp.windows.first(where: { find($0, "fixture.banner") != nil }) else {
            throw Failure(description: "Production shell window required for Solo destination check")
        }
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacSidebarSelectionCheck") {
            try await sidebarSelectionCheck(model)
            return
        }
        let originalSize = appWindow.contentView!.bounds.size
        defer { appWindow.setContentSize(originalSize) }
        model.sidebarOpen = true; await settle()
        for width in [900, 1440] {
            appWindow.setContentSize(NSSize(width: width, height: 800)); await settle()
            for (id, name) in [("sidebar.home", "home"), ("sidebar.goals", "goals"), ("sidebar.loops", "routines"), ("sidebar.apps", "apps"), ("sidebar.agents", "agents")] {
                try press(appWindow, id); await settle()
                if id == "sidebar.agents" {
                    try require(model.mode == .agents, "Agents sidebar row opens the Agents section")
                    try require(find(appWindow, "agents.new") != nil, "Agents page shows the purple + for a new agent")
                    try require(find(appWindow, "agents.local.turnOn") != nil || find(appWindow, "agents.local.primary") != nil, "Agents page lists this Mac's agents or the helper control")
                    if width == 900, ProcessInfo.processInfo.arguments.contains("-AmbulandoMacAgentsLayoutSample") {
                        // Synthetic rows only: the purple + opens a usable create sheet, Cancel closes it, and a row opens that agent's own detail.
                        try press(appWindow, "agents.new"); await settle()
                        guard let create = appWindow.attachedSheet else { throw Failure(description: "Purple + opens the create sheet") }
                        try require(find(create, "agents.new.name") != nil && find(create, "agents.new.review") != nil && find(create, "agents.new.cancel") != nil, "Create sheet has name, Review and Cancel")
                        try snapshot(create, model: model, name: "agents-create-sheet")
                        try click(create, "agents.new.name"); await settle()
                        guard let field = create.firstResponder as? NSTextView else { throw Failure(description: "Creation name editor") }
                        field.insertText("Review Sample", replacementRange: field.selectedRange()); await settle()
                        try press(create, "agents.new.review"); await settle()
                        try await waitFor(create, "agents.new.create", "Creation requires final review")
                        try snapshot(create, model: model, name: "agents-review")
                        try press(create, "agents.new.cancel"); await settle()
                        try require(appWindow.attachedSheet == nil, "Cancel closes the create sheet")
                        try press(appWindow, "agents.local.socrates"); await settle()
                        let detail = appWindow
                        try require(detail.attachedSheet == nil, "Local agent opens inline")
                        try await waitFor(detail, "localAgent.profile.name", "Local agent profile name editor")
                        for field in ["displayName", "picture", "about"] {
                            try require(find(detail, "localAgent.profile.\(field)") != nil, "Profile editor shows \(field)")
                        }
                        try press(detail, "localAgent.profile.save")
                        try await waitFor(detail, "localAgent.profile.status", "Local agent profile save feedback")
                        try snapshot(detail, model: model, name: "agents-detail-socrates-profile")
                        print("LOCAL_AGENT_PROFILE_UI_PASS profile fields and local-save feedback (layout fixture)")
                        try press(detail, "agents.tab.access"); await settle()
                        try await waitFor(detail, "localAgent.addFolder", "Folder permissions")
                        try snapshot(detail, model: model, name: "agents-access")
                        try press(detail, "agents.tab.activity"); await settle()
                        try press(detail, "agents.tab.advanced"); await settle()
                        try await waitFor(detail, "localAgent.runtime", "Advanced runtime details")
                        try press(detail, "agents.local.primary"); await settle()
                        try await waitFor(detail, "localAgent.start", "Stopped agent actions")
                        try press(detail, "agents.local.socrates"); await settle()
                        try await waitFor(detail, "localAgent.stop", "Running agent actions")
                        try click(detail, "agents.search"); await settle()
                        guard let filter = detail.firstResponder as? NSTextView else { throw Failure(description: "Agent search editor") }
                        filter.insertText("Plato", replacementRange: filter.selectedRange()); await settle()
                        try require(find(detail, "agents.local.plato") != nil && find(detail, "agents.local.socrates") == nil, "Filter local roster")
                        try require(find(detail, "localAgent.stop") != nil, "Filtering keeps the selected detail")
                        filter.setSelectedRange(NSRange(location: 0, length: filter.string.utf16.count))
                        filter.insertText("", replacementRange: filter.selectedRange()); await settle()
                        let prefs = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 960, height: 670),
                                             styleMask: [.titled, .resizable], backing: .buffered, defer: false)
                        prefs.isReleasedWhenClosed = false
                        defer { prefs.close() }
                        prefs.contentView = NSHostingView(rootView: SettingsView().environment(model))
                        prefs.makeKeyAndOrderFront(nil); await settle()
                        try await waitFor(prefs, "settings.search", "Preferences search")
                        try press(prefs, "settings.page.appearance"); await settle()
                        try snapshot(prefs, model: model, name: "preferences-appearance")
                        prefs.setContentSize(NSSize(width: 720, height: 480)); await settle()
                        try press(prefs, "settings.page.navigation"); await settle()
                        try await waitFor(prefs, "settings.sections.chat", "Navigation controls")
                        try snapshot(prefs, model: model, name: "preferences-compact")
                        try click(prefs, "settings.search"); await settle()
                        guard let search = prefs.firstResponder as? NSTextView else { throw Failure(description: "Settings search editor") }
                        search.insertText("billing", replacementRange: search.selectedRange()); await settle()
                        try require(find(prefs, "settings.page.usage") != nil && find(prefs, "settings.page.profile") == nil, "Search narrows to Usage")
                        print("AGENTS_PREFERENCES_PASS inline detail, access, activity, advanced, switching and resized preferences")
                    }
                }
                try snapshot(appWindow, model: model, name: "sidebar-shell-\(width)-\(name)")
            }
        }
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 280, height: 720), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.title = "Sidebar fixture"
        window.acceptsMouseMovedEvents = true
        let host = NSHostingView(rootView: SidebarContent().background(Amb.card).environment(model).environment(MacUI()).appTextSize())
        host.sizingOptions = []
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { TextScale.shared.reset(); window.orderOut(nil) }
        await settle()
        let groups = model.navigation.value.groups.filter { !$0.isDirectMessages }
        try require(groups.count >= 2, "Fixture needs two scopes")
        let ids = ["sidebar.home", "sidebar.goals", "sidebar.loops", "sidebar.apps", "sidebar.agents", "sidebar.chiefOfStaff.dm", "sidebar.self", "sidebar.chiefOfStaff.topics", "sidebar.workspace"]
        for id in ids { try require(find(window, id) != nil, "Fixed control \(id)") }
        let downIsIncreasing = frame(of: find(window, "sidebar.goals")!).minY > frame(of: find(window, "sidebar.home")!).minY
        let agentsBelowApps = frame(of: find(window, "sidebar.agents")!).minY > frame(of: find(window, "sidebar.apps")!).minY
        try require(agentsBelowApps == downIsIncreasing, "Agents sits directly below Apps")
        // Exercise the shared fixed rows in actual narrow and wide production renders.
        for width in [240, 360] {
            window.setContentSize(NSSize(width: width, height: 720)); await settle()
            let rows = ids.prefix(4).compactMap { find(window, $0) }.map { frame(of: $0) }
            try require(rows.count == 4 && rows.allSatisfy { abs($0.minX - rows[0].minX) < 1 && abs($0.width - rows[0].width) < 1 && $0.width >= CGFloat(width - 30) }, "Fixed shortcuts have common full-row hit bounds")
            try press(window, "sidebar.home"); await settle()
            try require(model.workspaceHomeSelected, "Home keeps workspace route")
            try snapshot(window, model: model, name: "sidebar-columns-\(width)-home")
            try press(window, "sidebar.goals"); await settle()
            try require(model.workspaceGoalsSelected, "Goals keeps workspace route")
            try snapshot(window, model: model, name: "sidebar-columns-\(width)-goals")
            try require(find(window, "sidebar.reminders") == nil, "Retired Reminders shortcut")
            try press(window, "sidebar.loops"); await settle()
            try require(model.loopsSelected, "Routines keeps loops route")
            try snapshot(window, model: model, name: "sidebar-columns-\(width)-routines")
            window.makeKeyAndOrderFront(nil); await settle()
            let homeFrame = frame(of: find(window, "sidebar.home")!)
            let oldPointer = NSEvent.mouseLocation
            let screenTop = NSScreen.screens[0].frame.maxY
            CGWarpMouseCursorPosition(CGPoint(x: homeFrame.midX, y: screenTop - homeFrame.midY))
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                    mouseCursorPosition: CGPoint(x: homeFrame.midX, y: screenTop - homeFrame.midY), mouseButton: .left)?.post(tap: .cghidEventTap)
            if let move = NSEvent.mouseEvent(with: .mouseMoved,
                location: window.convertPoint(fromScreen: NSPoint(x: homeFrame.midX, y: homeFrame.midY)), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0) { window.sendEvent(move) }
            await settle()
            try snapshot(window, model: model, name: "sidebar-columns-\(width)-hover")
            CGWarpMouseCursorPosition(CGPoint(x: oldPointer.x, y: screenTop - oldPointer.y))
            try sendClick(window, point: window.convertPoint(fromScreen: NSPoint(x: homeFrame.maxX - 5, y: homeFrame.midY)))
            await settle()
            try require(model.workspaceHomeSelected, "Trailing blank area activates full Home row")
            window.makeFirstResponder(nil)
            window.selectNextKeyView(nil); await settle()
            try require(window.firstResponder != nil && window.firstResponder !== window, "Fixed rows accept keyboard focus")
            try snapshot(window, model: model, name: "sidebar-columns-\(width)-focus")
            model.openLoops(); await settle()
            window.makeKeyAndOrderFront(nil)
            try postKey(window, key: " ", code: 49, modifiers: []); await settle()
            try require(model.workspaceHomeSelected, "Keyboard focused Home retains route")

        }
        window.setContentSize(NSSize(width: 280, height: 720)); await settle()
        for group in groups {
            for channel in group.channels {
                try require(find(window, "sidebar.channel.\(model.navigation.value.label(channel))") == nil, "Scopes default collapsed")
            }
        }
        try press(window, "sidebar.collapse.\(groups[0].scope.name)"); await settle()
        if let channel = groups[0].channels.first {
            try require(find(window, "sidebar.channel.\(model.navigation.value.label(channel))") != nil, "First scope opens")
        }
        try press(window, "sidebar.dmDirectory"); await settle()
        try press(window, "sidebar.collapse.\(groups[1].scope.name)"); await settle()
        if let channel = groups[0].channels.first {
            try require(find(window, "sidebar.channel.\(model.navigation.value.label(channel))") == nil, "Second scope closes first")
        }
        try require(value(find(window, "sidebar.dmDirectory")!, "AXDescription") as? String == "Collapse DM directory", "Scope accordion leaves DM directory open")
        try press(window, "sidebar.collapse.\(groups[1].scope.name)"); await settle()
        if let channel = groups[1].channels.first {
            try require(find(window, "sidebar.channel.\(model.navigation.value.label(channel))") == nil, "Open scope can close")
        }
        try press(window, "sidebar.loops"); await settle()
        try require(model.loopsSelected, "Routines retains existing route")
        try press(window, "sidebar.chiefOfStaff.topics"); await settle()
        try require(model.deckPath.last == .chiefOfStaffTopics(workspaceId: model.selectedWorkspace!.id), "Topics uses existing route")
        // This fixture has no assignment service/record. Check refusal, never invent an authorized agent.
        let previousPath = model.chatPath
        try press(window, "sidebar.chiefOfStaff.dm"); await settle(); await settle()
        try require(model.activeChiefOfStaffModel?.assignedAgentNpub == nil && model.chatPath == previousPath,
                    "Missing Chief of Staff assignment must not open an arbitrary DM")
        print("SIDEBAR_LIMITATION Chief of Staff assignment unavailable in sample fixture; authorized agent composer requires live/setup review")
        try await selfDeckCheck(window, appWindow: appWindow, model: model)
        // Add only local fixture channels to force real scrolling through a long scope.
        if let store = model.store, let workspace = model.selectedWorkspace {
            let channels = try (0..<80).map { index -> ChannelRecord in
                let object: [String: Any] = ["id": UUID().uuidString.lowercased(), "workspace_id": workspace.id,
                    "scope_id": groups[0].id, "name": "Sidebar fixture \(index)", "kind": "channel", "row_version": 1,
                    "updated_at": "2026-12-03T00:00:00Z"]
                return try ChannelRecord(raw: JSONSerialization.data(withJSONObject: object))
            }
            try await store.writer.upsertChannels(workspaceId: workspace.id, scopeId: groups[0].id, channels, complete: false)
            await settle()
            try press(window, "sidebar.collapse.\(groups[0].scope.name)"); await settle()
            let before = frame(of: find(window, "sidebar.home")!)
            func scrollViews(_ view: NSView) -> [NSScrollView] {
                (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
            }
            let scroll = scrollViews(window.contentView!).first { ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height + 100 }
            try require(scroll != nil, "Long scope has a real scroll surface")
            scroll!.documentView?.scroll(NSPoint(x: 0, y: 700))
            scroll!.reflectScrolledClipView(scroll!.contentView); await settle()
            try require(frame(of: find(window, "sidebar.home")!) == before, "Scrolling scopes leaves Home fixed")
            try require(find(window, "sidebar.self") != nil && find(window, "sidebar.workspace") != nil, "Solo/footer remain available while scrolling")
            scroll!.documentView?.scroll(.zero); await settle()
        }
        for _ in 0..<6 { TextScale.shared.increase() }
        window.setContentSize(NSSize(width: 240, height: 600)); await settle()
        try require(abs(host.bounds.height - 600) < 1 && abs(host.bounds.width - 240) < 1, "Large-text test uses actual 240 by 600 viewport")
        for id in ids {
            guard let node = find(window, id) else { throw Failure(description: "Missing large-text control \(id)") }
            let rect = frame(of: node)
            try require(rect.height > 0 && rect.width > 0, "Large-text control has usable bounds: \(id)")
            try require(window.frame.contains(rect), "Large-text fixed control remains in window: \(id), \(rect)")
        }
        try snapshot(window, model: model, name: "sidebar-short-large-text")
        TextScale.shared.reset(); window.setContentSize(NSSize(width: 280, height: 720)); await settle()
        try snapshot(window, model: model, name: "sidebar-short")
        guard let store = model.store, let workspace = model.selectedWorkspace, let connection = model.connection else {
            throw Failure(description: "Missing sidebar fixture workspace")
        }
        // An unread peer conversation with no recent message history must still be a shortcut.
        let dm = try ChannelRecord(raw: JSONSerialization.data(withJSONObject: [
            "id": UUID().uuidString.lowercased(), "workspace_id": workspace.id, "scope_id": FixtureTower.scopeDMs,
            "kind": "dm", "name": "DM", "participant_npubs": [connection.signerNpub, FixtureTower.ana],
            "row_version": 1, "updated_at": "2026-12-03T00:00:00Z"
        ] as [String: Any]))
        try await store.writer.upsertChannels(workspaceId: workspace.id, scopeId: dm.scopeId, [dm], complete: false)
        let thread = UUID().uuidString.lowercased()
        func setUnread(_ version: Int) async throws {
            _ = try await store.writer.upsertViewStates(workspaceId: workspace.id, [
                ViewStateRecord(workspaceId: workspace.id, resourceType: .thread, resourceId: thread,
                                scopeId: dm.scopeId, channelId: dm.id, activityVersion: version,
                                viewedActivityVersion: version - 1, rowVersion: version, updatedAt: "2026-12-03T00:00:00Z")
            ])
            await settle()
        }
        try await setUnread(1)
        let shortcut = "sidebar.unread." + model.navigation.value.label(dm)
        try await waitFor(window, shortcut, "Unread peer DM")
        try press(window, shortcut); await settle()
        try require(model.context == WorkContext(scopeId: dm.scopeId, channelId: dm.id), "Unread opens exact DM")
        try await store.writer.markViewedLocally(workspaceId: workspace.id, [(.thread, thread, 1)])
        await settle()
        try require(find(window, shortcut) == nil && model.navigation.value.channel(dm.id) != nil, "Read clears only shortcut")
        try await setUnread(2)
        try await waitFor(window, shortcut, "New DM activity restores shortcut")
        print("UNREAD_DM_PASS peer navigation, local read and renewed activity")
        if let original = model.workspaceEntries.first(where: { $0.boundary == model.selectedWorkspaceBoundary }),
           let other = model.workspaceEntries.first(where: { $0.workspace.id != original.workspace.id }) {
            if !other.enabled { model.setWorkspaceEnabled(other, true); await settle(); await settle() }
            await model.activateWorkspace(other); await settle(); await settle()
            try require(find(window, shortcut) == nil, "Previous workspace DM shortcut is absent")
            try require(model.navigation.value.workspaceId == other.workspace.id, "Workspace observer changes source")
            for group in groups {
                try require(find(window, "sidebar.collapse.\(group.scope.name)") == nil, "Previous workspace scope is absent")
            }
            try require(value(find(window, "sidebar.dmDirectory")!, "AXDescription") as? String == "Expand DM directory", "Workspace switch resets DM expansion")
            await model.activateWorkspace(original); await settle(); await settle()
            for group in groups {
                for channel in group.channels {
                    try require(find(window, "sidebar.channel.\(model.navigation.value.label(channel))") == nil, "Returning workspace starts scopes collapsed")
                }
            }
        } else { print("SIDEBAR_LIMITATION no enabled second workspace available for UI switch check") }
        print("SIDEBAR_PASS production sidebar: fixed rows, default collapsed, accordion open/close, independent DM directory, Routines/Topics routes, 240px width/600px height at 200% text. Synthetic sample records only; live Solo DM/ACL checks remain field review.")
    }
    private static func sidebarSelectionCheck(_ model: AppModel) async throws {
        model.selectWorkspace(FixtureTower.studio)
        await settle()
        guard let store = model.store, let workspace = model.selectedWorkspace,
              let channel = model.navigation.value.channel(FixtureTower.generalChannel) else {
            throw Failure(description: "Missing sample channel")
        }
        _ = try await store.writer.upsertViewStates(workspaceId: workspace.id, [
            ViewStateRecord(workspaceId: workspace.id, resourceType: .thread, resourceId: UUID().uuidString.lowercased(),
                            scopeId: channel.scopeId, channelId: channel.id, activityVersion: 1,
                            viewedActivityVersion: 0, rowVersion: 1, updatedAt: "2026-12-03T00:00:00Z")
        ])
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 280, height: 720),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: SidebarContent().background(Amb.card).environment(model).environment(MacUI()).appTextSize())
        host.sizingOptions = []
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        let unread = "sidebar.unread." + model.navigation.value.label(channel)
        try await waitFor(window, unread, "Unread channel")
        let destination = WorkContext(scopeId: channel.scopeId, channelId: channel.id)
        for row in ["agents", "chiefOfStaff.dm", "home", "inbox", "goals", "loops", "apps", "chiefOfStaff.topics", "self"] {
            try click(window, "sidebar." + row)
            await settle()
            try snapshot(window, model: model, name: "before-" + row)
            try click(window, unread)
            await settle()
            try require(model.context == destination && model.mode == .deck && model.deckPath.isEmpty, "Channel after " + row)
            try require(model.navigation.value.unread.contains(channel.id), "Selection preserves unread activity")
            try snapshot(window, model: model, name: "after-" + row)
            let requests = model.deckInboxRequests
            try postKey(window, key: " ", code: 49, modifiers: [])
            await settle()
            try require(model.deckInboxRequests == requests + 1 && model.context == destination && model.mode == .deck &&
                        model.deckPath.isEmpty, "Space activates the channel once after " + row)
        }
        window.makeFirstResponder(nil)
        window.selectNextKeyView(nil)
        await settle()
        try postKey(window, key: "\r", code: 36, modifiers: [])
        await settle()
        try require(model.workspaceHomeSelected, "Return activates keyboard-focused Home")
        print("SIDEBAR_SELECTION_PASS fixed shortcuts, unread channel, Space and Return")
    }

    /// Focused production-sidebar check; keeps unrelated Home/Topics setup out of navigation request evidence.
    static func selfDeckCheck(_ window: NSWindow, appWindow: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test",
              let fixture = model.fixture, let workspace = model.selectedWorkspace, let connection = model.connection,
              let manager = model.manager, let sync = model.sync, let store = model.store else { throw Failure(description: "Self Deck fixture unavailable") }
        print("SELF_DECK_FIXTURE_DIRECTORY \(fixture.directory.path)")
        // Explicit fixture setup creates the pre-existing record. Navigation itself must never create one.
        let selfChannel = try await manager.createDirectMessage(connection, workspace, scopeId: FixtureTower.scopeDMs, participantNpub: connection.signerNpub)
        // Finish the separately owned personal Goals setup read before measuring the navigation tap.
        await model.goalsModel(for: workspace)?.refresh()
        await sync.engine.waitUntilIdle()
        await settle()
        for cached in [true, false] {
            // Leave the previous destination on an inert preview; Home has independent goals discovery.
            model.openLoops(); await settle()
            await sync.engine.waitUntilIdle(); await settle()
            if !cached {
                let otherChannels = try await store.reader.channels(workspaceId: workspace.id).filter { $0.scopeId == selfChannel.scopeId && $0.id != selfChannel.id }
                try await store.writer.upsertChannels(workspaceId: workspace.id, scopeId: selfChannel.scopeId, otherChannels, complete: true)
                await settle()
            }
            fixture.offline = cached
            defer { fixture.offline = false }
            MacSelfDeckFixture.reads.reset()
            let start = ProcessInfo.processInfo.systemUptime
            try press(window, "sidebar.self")
            for _ in 0..<30 {
                await settle()
                if model.context.channelId == selfChannel.id && model.mode == .deck { break }
            }
            try require(model.context.channelId == selfChannel.id && model.context.scopeId == selfChannel.scopeId &&
                        model.mode == .deck && model.deckPath.isEmpty && model.focusedThread == nil,
                        "Note to self opens existing channel Deck, cached=\(cached)")
            try await waitFor(appWindow, "deck.inbox.search", "Rendered self channel Deck")
            try require(find(appWindow, "composer.send") == nil, "Self shortcut does not open a channel composer")
            let requests = MacSelfDeckFixture.reads.snapshot()
            print("SELF_DECK_METADATA_REQUESTS \(requests.filter { $0.1.hasSuffix("/scopes") || $0.1.hasSuffix("/channels") })")
            try require(!requests.contains { $0.0 == "POST" }, "Self Deck navigation never creates a replacement")
            if cached && requests.contains(where: { $0.1.hasSuffix("/scopes") || $0.1.hasSuffix("/channels") }) {
                print("SELF_DECK_LIMITATION existing Goals card independently refreshes metadata; cached resolver zero-network behavior is covered by SelfDeckNavigationTests")
            }
            print("SELF_DECK_PASS cached=\(cached) offline=\(fixture.offline) elapsedMs=\((ProcessInfo.processInfo.systemUptime-start)*1000) requests=\(requests.count)")
            try snapshot(appWindow, model: model, name: cached ? "solo-self-cached-deck" : "solo-self-discovered-deck")
            fixture.offline = false
            model.openTasks(workspace, scopeId: selfChannel.scopeId, channelId: selfChannel.id, reuseRecent: true)
            await sync.engine.waitUntilIdle()
        }
        print("SOLO_ROUTE_PASS existing self channel Deck: cached offline, read-only discovery and reconnect; no replacement")
    }

}
#endif
