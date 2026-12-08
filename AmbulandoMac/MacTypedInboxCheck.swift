#if DEBUG
import AppKit
import SwiftUI
import AmbulandoCore

extension MacThreadRegression {
    /// Personal Inbox on a TYPED workspace (the Studio fixture, `-AmbulandoFixtureAppData`, installed manifest = the reviewed version 2):
    /// the Inbox opens from local state and says the manager's one-time update is needed; a capture is kept locally and nothing is
    /// written to Tower; opening and cancelling the review contacts no manifest route; the review shows the exact bundled checksum;
    /// one confirmation stages, compares, approves and reads the installation back (and only then clears the notice). The fixture is a
    /// local stand-in for Tower: this proves the app flow and request order, not a live NStack.
    static func typedInboxCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", let tower = model.fixture?.tower, let appData = tower.appData,
              let workspace = model.selectedWorkspace else { throw Failure(description: "Typed Inbox check requires the isolated Test app with -AmbulandoFixtureAppData") }
        guard let appWindow = NSApp.windows.first(where: { find($0, "fixture.banner") != nil }) else { throw Failure(description: "Production shell window required") }
        appWindow.setContentSize(NSSize(width: 1400, height: 900))
        model.sidebarOpen = true; await settle()
        func manifestCalls() -> [String] { appData.requestLog.filter { $0.hasPrefix("PUT ") && $0.hasSuffix("/manifest") || $0.contains("/manifest/approve") } }
        func inboxWrites() -> [String] { appData.requestLog.filter { $0.contains("/tables/") && ($0.hasPrefix("POST") || $0.hasPrefix("PATCH")) && !$0.contains("resource_view_states") } }
        func sheet() -> NSWindow? { appWindow.attachedSheet ?? NSApp.windows.first { find($0, "inbox.review.title") != nil } }
        func waitFor(_ id: String, in target: @autoclosure () -> NSWindow?, _ what: String, seconds: Double = 15) async throws {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { if let w = target(), find(w, id) != nil { return }; try? await Task.sleep(for: .milliseconds(100)) }
            if let w = target() { dump(w) }
            throw Failure(description: "Timed out: \(what)")
        }

        if let runtime = model.workspaceEntries.first(where: { $0.workspace.id == workspace.id })?.runtime {
            print("TYPED_INBOX runtime core=\(runtime.coreRuntime != nil) inbox=\(runtime.personalInbox != nil) typed=\(runtime.typedInbox != nil) failure=\(runtime.typedInboxFailure ?? "none") owner=\(workspace.ownerNpub ?? "nil") signer=\(model.workspaceEntries.first { $0.workspace.id == workspace.id }?.boundary.signerNpub ?? "nil") entryOwner=\(model.workspaceEntries.first { $0.workspace.id == workspace.id }?.workspace.ownerNpub ?? "nil")"); fflush(stdout)
        }
        // Opening Inbox renders at once; a typed workspace has a working capture path (it is not "unavailable").
        try press(appWindow, "sidebar.inbox")
        try await waitFor("inbox.screen", in: appWindow, "Inbox screen opens")
        try require(model.personalInboxSelected, "Inbox route selected for \(workspace.label)")
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacTypedInboxMember") {
            // A plain member sees what is missing but is never offered the manager's review; nothing contacts the manifest routes.
            try await waitFor("inbox.typedBanner", in: appWindow, "a member sees the update notice")
            try require(containsText(appWindow, "manager approves"), "the member is told the manager approves")
            try require(find(appWindow, "inbox.typedReview") == nil, "a member is not offered the review")
            try require(find(appWindow, "inbox.typedRecheck") != nil, "a member can check again")
            try require(manifestCalls().isEmpty && !appData.typedInboxApproved, "no manifest route was contacted for a member")
            print("PASS typed Inbox (member): notice only, no review offered, no manifest request"); fflush(stdout)
            return
        }
        try await waitFor("inbox.typedReview", in: appWindow, "the owner is offered the one-time review")
        try require(find(appWindow, "inbox.unavailable") == nil, "a typed workspace is no longer told it cannot use the Inbox")
        try require(containsText(appWindow, "manager approves"), "the notice says the manager approves a one-time update")
        try require(containsText(appWindow, "captures stay saved"), "the notice says captures stay saved on this device")

        // A capture before approval is saved locally and nothing reaches the Inbox tables.
        guard let target = model.personalInboxTarget(workspaceId: workspace.id), target.typed != nil else { throw Failure(description: "typed Inbox target") }
        let captureId = try await model.savePersonalInboxCapture(text: "Typed capture before approval", in: target)
        let notice = try await model.sendPersonalInboxCapture(captureId, in: target)
        try await waitForText(appWindow, "Typed capture before approval", "the capture card shows from local state", seconds: 10)
        try require(inboxWrites().isEmpty, "nothing is written to Tower before approval: \(inboxWrites())")
        let queued = try await target.store.reader.retryablePersonalInboxOutbox(workspaceId: workspace.id, includeFailed: false, captureItemId: captureId)
        try require(queued.count == 1 && queued[0].state != "failed", "the capture stays queued exactly as saved (\(queued.map(\.state)), notice \(notice ?? "none"))")
        try require(manifestCalls().isEmpty, "no manifest route was contacted yet")

        // The review shows exactly what the manifest adds, keeps and permits, with the full checksum. Cancelling changes nothing.
        try press(appWindow, "inbox.typedReview")
        try await waitFor("inbox.review.approve", in: sheet(), "the review dialog offers the update")
        guard let reviewWindow = sheet(), let checksum = find(reviewWindow, "inbox.review.checksum") else { throw Failure(description: "checksum shown") }
        let shown = (value(checksum, "AXValue") as? String) ?? ""
        try require(shown == TypedInboxPackage.reviewedVersion3Sha256, "the dialog shows the full reviewed checksum: \(shown)")
        try require(containsText(reviewWindow, "Approve version 3"), "the confirming action names the version")
        try require(containsText(reviewWindow, "comment.create"), "the producer permission is listed")
        try require(manifestCalls().isEmpty, "opening the review contacts no manifest route")
        try press(reviewWindow, "inbox.review.cancel"); await settle()
        try require(manifestCalls().isEmpty, "cancelling contacts no manifest route: \(manifestCalls())")
        try require(!appData.typedInboxApproved && find(appWindow, "inbox.typedReview") != nil, "cancelling leaves the update unapproved and offered")

        // One confirmation: stage, compare, approve, read back; only then does the notice clear.
        try press(appWindow, "inbox.typedReview")
        try await waitFor("inbox.review.approve", in: sheet(), "the review dialog opens again")
        try press(sheet()!, "inbox.review.approve")
        let end = Date().addingTimeInterval(20)
        while !appData.typedInboxApproved, Date() < end { try? await Task.sleep(for: .milliseconds(100)) }
        try require(appData.typedInboxApproved, "the update was approved")
        let calls = manifestCalls()
        try require(calls.count == 2 && calls[0].hasPrefix("PUT ") && calls[0].hasSuffix("/manifest") && calls[1].hasPrefix("POST ") && calls[1].hasSuffix("/manifest/approve"), "stage then approve exactly once each: \(calls)")
        let readEnd = Date().addingTimeInterval(15)
        while !appData.requestLog.contains(where: { $0.contains("/capabilities") && $0.contains("[profile 3]") }), Date() < readEnd { try? await Task.sleep(for: .milliseconds(100)) }
        let log = appData.requestLog
        guard let approveIndex = log.firstIndex(where: { $0.contains("/manifest/approve") }) else { throw Failure(description: "approve logged") }
        try require(log[(approveIndex + 1)...].contains { $0.contains("/capabilities") && $0.contains("[profile 3]") }, "the installation is read back with the approved profile before any Inbox write: \(log.suffix(10))")
        let readback = log[(approveIndex + 1)...].firstIndex { $0.contains("/capabilities") && $0.contains("[profile 3]") } ?? Int.max
        try require(!log[(approveIndex + 1)...].prefix { !$0.contains("[profile 3]") }.contains { $0.contains("/tables/inbox_") || $0.hasSuffix("/batch") }, "no Inbox table was touched before the read-back (\(readback))")
        let cleared = Date().addingTimeInterval(15)
        while find(appWindow, "inbox.typedBanner") != nil, Date() < cleared { try? await Task.sleep(for: .milliseconds(100)) }
        try require(find(appWindow, "inbox.typedBanner") == nil, "the update notice clears once the installation reads back as the approved profile")
        try require(containsText(appWindow, "Typed capture before approval"), "the saved capture is still there")
        let kept = try await target.store.reader.retryablePersonalInboxOutbox(workspaceId: workspace.id, includeFailed: true, captureItemId: captureId)
        try require(kept.count == 1 && kept[0].operationId == queued[0].operationId, "the capture keeps its original operation id and bytes")
        print("PASS typed Inbox: banner, local capture kept, review shows \(shown.prefix(12))…, cancel silent, one-tap stage→approve→read-back: \(calls)"); fflush(stdout)
    }
    /// The Chief of Staff settings row for the topic index update, on a typed workspace whose Inbox is approved (installed = Inbox version 3,
    /// exactly Pete's workspace). The owner must see the one-time review offered; the row must never be silently absent.
    static func cosTablesRowCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", let appData = model.fixture?.tower.appData,
              let workspace = model.selectedWorkspace, let connection = model.connection,
              let entry = model.workspaceEntries.first(where: { $0.workspace.id == workspace.id }), let typed = entry.runtime?.typedInbox else {
            throw Failure(description: "CoS tables row check requires the isolated Test app with -AmbulandoFixtureAppData on a typed workspace")
        }
        print("COS_TABLES target=\(model.chiefOfStaffTablesTarget() != nil) owner=\(entry.workspace.ownerNpub ?? "nil") signer=\(entry.boundary.signerNpub) package=\(typed.chiefOfStaffPackage != nil)"); fflush(stdout)
        guard let v3 = typed.package.profiles.first(where: { $0.version == 3 }) else { throw Failure(description: "bundled Inbox v3") }
        _ = try await typed.approve(v3)
        try require(appData.typedInboxApproved, "the fixture Inbox is approved (installed = Inbox v3)")
        let requestsBeforeOpen = appData.requestLog.count
        let host = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1100, height: 780), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        defer { host.close() }
        host.contentView = NSHostingView(rootView: WorkspaceManagementView(workspace: workspace, connection: connection, initialSection: .chiefOfStaff).environment(model))
        host.makeKeyAndOrderFront(nil)
        let end = Date().addingTimeInterval(20)
        while Date() < end, find(host, "cos.tables.review") == nil { try? await Task.sleep(for: .milliseconds(200)) }
        if find(host, "cos.tables.review") == nil { dump(host) }
        print("COS_TABLES requests after opening Settings: \(appData.requestLog.dropFirst(requestsBeforeOpen).filter { $0.contains("capabilities") }.count) capabilities, \(appData.requestLog.count - requestsBeforeOpen) total"); fflush(stdout)
        try require(find(host, "cos.tables.status") != nil || find(host, "cos.tables.review") != nil, "the tables row always renders a state")
        try require(find(host, "cos.tables.review") != nil, "the owner is offered the topic index review")
        try require(!appData.requestLog.dropFirst(requestsBeforeOpen).contains { $0.contains("/manifest") }, "opening Settings contacts no manifest route")
        print("PASS CoS tables row: owner sees the review; no manifest request"); fflush(stdout)
    }
}
#endif
