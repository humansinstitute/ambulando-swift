#if DEBUG
import AppKit
import SwiftUI
import AmbulandoCore

extension MacThreadRegression {
    /// Exercise the production sidebar with isolated sample records, without a member account.
    static func sidebarCheck(model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", model.fixture != nil else {
            throw Failure(description: "Isolated fixture required")
        }
        guard let appWindow = NSApp.windows.first(where: { find($0, "fixture.banner") != nil }) else {
            throw Failure(description: "Production shell window required for Solo destination check")
        }
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 280, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.title = "Sidebar fixture"
        let host = NSHostingView(rootView: SidebarContent().environment(model).environment(MacUI()).appTextSize())
        host.sizingOptions = []
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { TextScale.shared.reset(); window.orderOut(nil) }
        await settle()
        let groups = model.navigation.value.groups.filter { !$0.isDirectMessages }
        try require(groups.count >= 2, "Fixture needs two scopes")
        let ids = ["sidebar.home", "sidebar.goals", "sidebar.reminders", "sidebar.loops", "sidebar.chiefOfStaff.dm", "sidebar.self", "sidebar.chiefOfStaff.topics", "sidebar.workspace"]
        for id in ids { try require(find(window, id) != nil, "Fixed control \(id)") }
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
        let initialSelf = model.navigation.value.groups.flatMap(\.channels).filter {
            SidebarNavigation.isDirectMessageChannel($0) && SidebarNavigation.participants($0) == [model.connection!.signerNpub]
        }
        try require(initialSelf.isEmpty, "Fresh fixture must exercise self DM creation")
        try press(window, "sidebar.self")
        for _ in 0..<15 {
            await settle()
            if let channel = model.navigation.value.channel(model.context.channelId),
               SidebarNavigation.participants(channel) == [model.connection!.signerNpub] { break }
        }
        guard let selfChannel = model.navigation.value.channel(model.context.channelId) else { throw Failure(description: "Self DM route did not resolve") }
        try require(SidebarNavigation.participants(selfChannel) == [model.connection!.signerNpub], "Note to self opens viewer-only DM")
        func requireSelfComposer(_ phase: String) async throws {
            try require(model.mode == .chat && model.chatInboxRoute == nil &&
                        model.chatPath == [.channel(workspaceId: selfChannel.workspaceId, channelId: selfChannel.id)],
                        "\(phase): actual channel navigation path, not inbox context")
            try await waitFor(appWindow, "composer.send", "\(phase) rendered channel composer")
            try require(find(appWindow, "chat.inbox.search") == nil, "\(phase): channel destination replaces inbox")
            _ = try textView(appWindow)
        }
        try await requireSelfComposer("new self DM")
        try snapshot(appWindow, model: model, name: "solo-self-new-composer")
        // Leave the channel before reuse so a stale mounted composer cannot satisfy the regression.
        model.chatPath = []; model.show(.deck); await settle()
        try press(window, "sidebar.self"); await settle(); await settle()
        try require(model.context.channelId == selfChannel.id, "Note to self reuses same record")
        try await requireSelfComposer("reused self DM")
        let selfChannels = model.navigation.value.groups.flatMap(\.channels).filter {
            SidebarNavigation.isDirectMessageChannel($0) && SidebarNavigation.participants($0) == [model.connection!.signerNpub]
        }
        try require(selfChannels.map(\.id) == [selfChannel.id], "Reopening self DM creates no duplicate")
        try snapshot(appWindow, model: model, name: "solo-self-reused-composer")
        print("SOLO_ROUTE_PASS self creation and reuse: exact channel path and rendered production channel composer; inbox absent")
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
        TextScale.shared.reset(); window.setContentSize(NSSize(width: 280, height: 600)); await settle()
        try snapshot(window, model: model, name: "sidebar-short")
        if let original = model.workspaceEntries.first(where: { $0.boundary == model.selectedWorkspaceBoundary }),
           let other = model.workspaceEntries.first(where: { $0.workspace.id != original.workspace.id }) {
            if !other.enabled { model.setWorkspaceEnabled(other, true); await settle(); await settle() }
            await model.activateWorkspace(other); await settle(); await settle()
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
}
#endif
