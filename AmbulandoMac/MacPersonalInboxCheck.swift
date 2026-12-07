#if DEBUG
import AppKit
import AmbulandoCore

extension MacThreadRegression {
    /// Personal Inbox navigation in the production shell with the isolated (typed) fixture: Home > Inbox > Goals, the
    /// Inbox opens immediately from local state, a typed workspace keeps captures on this device (the manager's one-time update
    /// is checked in `typedInboxCheck`), and the Deck activity card keeps its unread semantics under the Activity name.
    static func personalInboxCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", model.fixture != nil,
              let workspace = model.selectedWorkspace else { throw Failure(description: "Personal Inbox check requires the isolated Mac Test fixture") }
        guard let appWindow = NSApp.windows.first(where: { find($0, "fixture.banner") != nil }) else {
            throw Failure(description: "Production shell window required")
        }
        appWindow.setContentSize(NSSize(width: 1400, height: 900))
        model.sidebarOpen = true; await settle()

        // Order: Inbox sits between Home and Goals.
        guard let home = find(appWindow, "sidebar.home"), let inbox = find(appWindow, "sidebar.inbox"), let goals = find(appWindow, "sidebar.goals") else {
            throw Failure(description: "Home, Inbox and Goals shortcuts are present")
        }
        let (homeY, inboxY, goalsY) = (frame(of: home).midY, frame(of: inbox).midY, frame(of: goals).midY)
        try require(homeY > inboxY && inboxY > goalsY, "Inbox is between Home and Goals (\(homeY), \(inboxY), \(goalsY))")

        // Opening Inbox renders local state at once; no network wait gates the screen.
        let started = ContinuousClock.now
        try press(appWindow, "sidebar.inbox")
        while find(appWindow, "inbox.screen") == nil {
            guard ContinuousClock.now - started < .seconds(5) else { throw Failure(description: "Inbox screen did not open") }
            try await Task.sleep(for: .milliseconds(5))
        }
        let opened = ContinuousClock.now - started
        try require(model.personalInboxSelected, "Inbox route selected for \(workspace.label)")
        // A typed workspace keeps captures locally and says what its installation lacks; it is no longer refused outright.
        try require(find(appWindow, "inbox.unavailable") == nil, "a typed workspace is not refused: captures are kept on this device")
        try require(find(appWindow, "inbox.capture.modal") == nil, "no capture sheet without a request")

        // Back to Home and Goals keeps their routes; Inbox selection clears.
        try press(appWindow, "sidebar.goals"); await settle()
        try require(model.workspaceGoalsSelected && !model.personalInboxSelected, "Goals replaces the Inbox route")

        // The Deck activity card is renamed only; it still follows the chosen channel.
        guard let channel = model.navigation.value.groups.flatMap(\.channels).first(where: { $0.id == FixtureTower.generalChannel }) else {
            throw Failure(description: "fixture general channel")
        }
        model.selectContext(WorkContext(scopeId: channel.scopeId, channelId: channel.id))
        model.deckPath = []; model.deckSurface = .dashboard; model.mode = .deck
        try await waitForText(appWindow, "Channel activity: #" + model.navigation.value.label(channel), "renamed channel activity card", seconds: 15)
        let milliseconds = Double(opened.components.attoseconds) / 1e15 + Double(opened.components.seconds) * 1000
        print("METRIC personal_inbox_open_ms=\(String(format: "%.1f", milliseconds))"); fflush(stdout)
    }
}
#endif
