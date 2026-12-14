#if DEBUG
import AppKit
import AmbulandoCore

extension MacThreadRegression {
    /// Real native split view, local fixture only. Relaunch uses the same Test-only persisted width and conversation.
    static func homeSidebarCheck(_ window: NSWindow, model: AppModel) async throws {
        func split(_ view: NSView) -> NSSplitView? {
            if let value = view as? NSSplitView, value.isVertical { return value }
            return view.subviews.lazy.compactMap { split($0) }.first
        }
        await settle()
        guard let divider = window.contentView.flatMap({ split($0) }) else { throw Failure(description: "Missing native sidebar split") }
        let initial = divider.arrangedSubviews[0].frame.width
        let seeded = ProcessInfo.processInfo.arguments.contains("-AmbulandoMacStartupThreadSeed")
        try snapshot(window, model: model, name: seeded ? "home-initial" : "home-restored")
        // The seed leaves the divider at a known 268 points. A later process must read that deliberate width,
        // rather than merely agree with a preference it might already have overwritten during launch.
        let fresh = ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureReset")
        let expected: CGFloat = fresh ? MacSidebarSizing.initial : 268
        try require(abs(initial - expected) < 2, "sidebar uses initial or retained width: \(initial), expected \(expected)")
        try require(find(window, "sidebar.home") != nil && find(window, "sidebar.workspace") != nil, "Home and workspace controls remain accessible")
        // Native drag uses NSSplitView's tracking loop, rather than replacing its size from SwiftUI state.
        let point = divider.convert(NSPoint(x: divider.arrangedSubviews[0].frame.maxX + divider.dividerThickness / 2,
                                           y: divider.bounds.midY), to: nil)
        let number = window.windowNumber
        let delta: CGFloat = initial < 280 ? 40 : -40
        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: number, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        DispatchQueue.global().async {
            for step in 1...5 {
                Thread.sleep(forTimeInterval: 0.04)
                let event = NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: point.x + delta * CGFloat(step) / 5, y: point.y),
                                              modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: number,
                                              context: nil, eventNumber: step, clickCount: 1, pressure: 1)!
                NSApp.postEvent(event, atStart: false)
            }
            let up = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: point.x + delta, y: point.y), modifierFlags: [],
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: number, context: nil, eventNumber: 6, clickCount: 1, pressure: 0)!
            NSApp.postEvent(up, atStart: false)
        }
        divider.mouseDown(with: down)
        await settle()
        let resized = divider.arrangedSubviews[0].frame.width
        try require(abs(resized - initial) > 10, "native sidebar divider remains draggable")
        model.show(.tasks); await settle(); model.showWorkspaceHome(); await settle()
        try require(abs(divider.arrangedSubviews[0].frame.width - resized) < 2, "navigation does not reset deliberate sidebar resize")
        try press(window, "sidebar.toggle"); await settle()
        try press(window, "sidebar.toggle"); await settle()
        try require(abs(divider.arrangedSubviews[0].frame.width - resized) < 2, "hide/reveal retains deliberate sidebar width")
        let original = window.frame
        window.setContentSize(NSSize(width: 900, height: 600)); await settle()
        try require(divider.arrangedSubviews[0].frame.width >= MacSidebarSizing.minimum - 1, "compact window keeps usable sidebar")
        try require(find(window, "sidebar.home") != nil && find(window, "sidebar.workspace") != nil, "compact Home/workspace controls remain accessible")
        divider.setPosition(MacSidebarSizing.minimum, ofDividerAt: 0); await settle()
        try require(find(window, "sidebar.home") != nil && find(window, "sidebar.workspace") != nil, "minimum width retains accessible controls")
        try snapshot(window, model: model, name: "home-minimum-compact")
        divider.setPosition(resized, ofDividerAt: 0); await settle()
        window.setFrame(original, display: true); await settle()
        divider.setPosition(268, ofDividerAt: 0); await settle()
        try require(abs(UserDefaults.standard.double(forKey: MacSidebarSizing.preference) - 268) < 2, "native width persists for the next process")
        print("HOME_SIDEBAR_PASS initial=\(initial) dragged=\(resized) final=\(divider.arrangedSubviews[0].frame.width) compact=900x600 retained=true")
        fflush(stdout)
    }

    /// Exercise the existing reference and notification dispatchers while a delayed local restore is in flight.
    static func homeExplicitRouteCheck(model: AppModel) async throws {
        guard let studio = model.workspaceEntries.first(where: { $0.workspace.id == FixtureTower.studio }),
              let lab = model.workspaceEntries.first(where: { $0.workspace.id == FixtureTower.lab }) else {
            throw Failure(description: "Missing route race fixture workspaces")
        }
        model.setWorkspaceEnabled(lab, true)
        await settle()
        await model.activateWorkspace(lab)
        let restore = Task { await model.activateWorkspace(studio, restoreSavedNavigation: false) }
        let deadline = ContinuousClock.now + .seconds(10)
        while model.selectedWorkspaceBoundary != studio.boundary, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(model.selectedWorkspaceBoundary == studio.boundary, "target workspace selected before delayed restore completes")
        model.openExternalRecord(kind: "channel", id: FixtureTower.generalChannel)
        let focusId = "f1c7bbbb-0000-4000-8000-000000009999"
        guard let notification = NotificationItem(json: ["id": "f1c7bbbb-0000-4000-8000-000000009998",
            "workspace_id": FixtureTower.studio, "change_seq": 1, "row_version": 1, "state": ["read": true],
            "action": ["target": ["kind": "thread", "thread_id": focusId]]]) else {
            throw Failure(description: "Invalid fixture notification")
        }
        _ = model.openNotification(notification)
        await restore.value
        await settle()
        try require(model.mode == .chat && model.context.channelId == FixtureTower.generalChannel,
                    "explicit channel route wins during delayed restore")
        try require(model.focusedThread?.threadId == focusId, "deliberate notification thread wins during delayed restore")
        model.focusedThread = nil
        print("HOME_EXPLICIT_PASS delayedRestore channelReference notificationThread")
        fflush(stdout)
    }

}
#endif
