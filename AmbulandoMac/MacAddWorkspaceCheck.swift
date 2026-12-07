#if DEBUG
import AppKit
import AmbulandoCore
import Foundation

/// Drives the real Add workspace SwiftUI view through its accessibility controls against the same real core
/// NStack fixture as the instance-code check. What is simulated is stated per step in the printed evidence:
/// the fixture signs for a fixed `https://instance.example` origin and a 403 for the denial step is injected.
extension MacThreadRegression {
    private static func awFind(_ window: NSWindow, _ id: String) -> NSObject? {
        if let node = find(window, id) { return node }
        if let sheet = window.attachedSheet { return awFind(sheet, id) }
        return nil
    }
    private static func awHasText(_ window: NSWindow, _ text: String) -> Bool {
        containsText(window, text) || (window.attachedSheet.map { awHasText($0, text) } ?? false)
    }
    private static func awPress(_ window: NSWindow, _ id: String) throws {
        guard let node = awFind(window, id) else { throw Failure(description: "Missing control: \(id)") }
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard node.responds(to: selector) else { throw Failure(description: "Control cannot press: \(id)") }
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        guard unsafeBitCast(node.method(for: selector), to: Action.self)(node, selector) else { throw Failure(description: "Press failed: \(id)") }
        print("PRESS \(id)"); fflush(stdout)
    }
    /// Presses once the control exists and accepts the press (SwiftUI re-enables controls a run loop after model changes).
    private static func awPressWhenReady(_ window: NSWindow, _ id: String, seconds: Double = 10) async throws {
        let end = Date().addingTimeInterval(seconds)
        while true {
            do { try awPress(window, id); return } catch { if Date() > end { throw error } }
            try await Task.sleep(for: .milliseconds(150))
        }
    }
    private static func awRoots(_ window: NSWindow) -> [NSWindow] {
        var roots = [window], next = window.attachedSheet
        while let sheet = next { roots.append(sheet); next = sheet.attachedSheet }
        return roots
    }
    /// Finds a control by accessibility role and visible title (SwiftUI gives disclosure triangles and segments no identifier).
    private static func awFindRole(_ window: NSWindow, _ role: String, title: String?) -> NSObject? {
        func search(_ object: Any, _ depth: Int) -> NSObject? {
            guard depth < 60 else { return nil }
            if value(object, "AXRole") as? String == role,
               title == nil || ["AXTitle", "AXDescription", "AXValue"].contains(where: { value(object, $0) as? String == title }) { return object as? NSObject }
            for child in children(object) { if let match = search(child, depth + 1) { return match } }
            return nil
        }
        for root in awRoots(window).reversed() { if let match = search(root, 0) { return match } }
        return nil
    }
    private static func awPressNode(_ node: NSObject, _ what: String) throws {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        if node.responds(to: selector), unsafeBitCast(node.method(for: selector), to: Action.self)(node, selector) { print("PRESS \(what)"); fflush(stdout); return }
        // Segment elements answer the AXPress action or accept AX selection instead of accessibilityPerformPress.
        if (node.accessibilityActionNames() as [NSAccessibility.Action]).contains(.press) {
            node.accessibilityPerformAction(.press); print("PRESS(action) \(what)"); fflush(stdout); return
        }
        if node.accessibilityIsAttributeSettable(.selected) {
            node.accessibilitySetValue(true, forAttribute: .selected); print("SELECT \(what)"); fflush(stdout); return
        }
        throw Failure(description: "Press failed: \(what)")
    }
    /// Chooses a route the way a user does: open Connection options on the visible card, press the route segment,
    /// and wait for the card to say it will connect over that route.
    private static func awChooseRoute(_ window: NSWindow, _ label: String) async throws {
        if awHasText(window, "Connecting over \(label)") { return }
        if awFindRole(window, "AXRadioButton", title: label) == nil {
            guard let triangle = awFindRole(window, "AXDisclosureTriangle", title: "Connection options") ?? awFindRole(window, "AXDisclosureTriangle", title: nil) else {
                throw Failure(description: "Connection options disclosure not found")
            }
            try awPressNode(triangle, "Connection options")
        }
        try await awWait("\(label) route control") { awFindRole(window, "AXRadioButton", title: label) != nil }
        try awPressNode(awFindRole(window, "AXRadioButton", title: label)!, "route \(label)")
        try await awWait("card shows Connecting over \(label)", seconds: 10) { awHasText(window, "Connecting over \(label)") }
    }
    private static func awWait(_ what: String, seconds: Double = 40, _ condition: @MainActor () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if condition() { return }; try await Task.sleep(for: .milliseconds(100)) }
        throw Failure(description: "Timed out waiting for \(what)")
    }
    private static func awControl(_ window: NSWindow, _ id: String, _ what: String, seconds: Double = 40) async throws {
        try await awWait(what, seconds: seconds) { awFind(window, id) != nil }
    }
    private static func awOpenSheet(_ window: NSWindow, model: AppModel) async throws {
        for entry in model.enabledWorkspaceEntries { model.setWorkspaceEnabled(entry, false) }
        try await awWait("empty selection") { model.enabledWorkspaceEntries.isEmpty && model.selectedWorkspaceBoundary == nil }
        try await awControl(window, "workspace.empty.choose", "empty workspace selection")
        try awPress(window, "workspace.empty.choose")
        try await awControl(window, "workspace.addTower", "chooser Add a workspace")
        try awPress(window, "workspace.addTower")
        try await awControl(window, "addworkspace.input", "Add a workspace sheet")
    }
    private static func awPaste(_ text: String) {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }
    private static func awCount(_ suffix: String, method: String) -> Int {
        MacInstanceFixture.requests.load().filter { $0.httpMethod == method && ($0.url?.path.hasSuffix(suffix) ?? false) }.count
    }
    private static func awApprovals() -> Int {
        MacInstanceFixture.requests.load().filter { $0.httpMethod == "POST" && ($0.url?.path.hasSuffix("/installation") ?? false) }.count
    }

    static func addWorkspaceCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".test") == true, let fixture = model.fixture,
              let root = ProcessInfo.processInfo.environment["INSTANCE_SWIFT_FIXTURE_ROOT"],
              let catalog = model.catalogStore, let owner = model.identity.npub else { throw Failure(description: "Owned Test fixture required") }
        let relaunch = ProcessInfo.processInfo.arguments.contains("-AmbulandoAddWorkspaceRelaunch")
        MacInstanceFixture.fips.save(model.fipsTransport)
        var evidence: [String] = []
        let ready = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent("ready.json"))) as! [String: Any]
        let port = ready["port"] as! Int
        var binding = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/__fresh_core_fixture/owner")!)
        binding.httpMethod = "POST"; binding.httpBody = try JSONSerialization.data(withJSONObject: ["owner_npub": owner])
        binding.setValue("application/json", forHTTPHeaderField: "Content-Type")
        _ = try await URLSessionTransport().send(binding)
        let (data, _) = try await URLSessionTransport().send(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v4/installation/connection-envelope")!))
        guard let code = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["envelope"] as? String else { throw Failure(description: "Producer connection code unavailable") }
        let names = ("Mac add-workspace one", "Mac add-workspace two", "Mac add-workspace foreign")
        let first = try await model.instanceCoreConnection(code, mode: "https")
        let existing = try await first.workspaces()
        model.cancelFreshCoreConnection()
        func flow() throws -> AddWorkspaceFlow { guard let value = AddWorkspaceFlow.current else { throw Failure(description: "no live Add workspace flow") }; return value }
        func paste(_ value: String) async throws {
            awPaste(value); try awPress(window, "addworkspace.paste")
            try await awControl(window, "addworkspace.continue", "confirmation card")
        }

        if relaunch {
            guard let one = existing.first(where: { $0.name == names.0 }), let two = existing.first(where: { $0.name == names.1 }) else { throw Failure(description: "fixture workspaces from the first run") }
            // Second launch of the same Test container: the opened workspace persisted and an interrupted setup resumes.
            let entry = model.workspaceEntries.first { $0.workspace.id == one.id }
            try require(entry?.enabled == true, "relaunch: opened workspace is still enabled")
            try await awWait("relaunch runtime") { entry?.runtime?.coreRuntime != nil && model.selectedWorkspaceBoundary == entry?.boundary }
            evidence.append("relaunch: first workspace restored enabled, selected and validated by the core runtime")
            try await awOpenSheet(window, model: model)
            try await awControl(window, "addworkspace.resume", "resume row after relaunch")
            try require(awHasText(window, "Continue setting up \(names.1)"), "relaunch: resume names the interrupted workspace")
            let proofsBefore = awCount("/api/v4/installation/identity-proof", method: "GET")
            try awPress(window, "addworkspace.resume")
            try await awControl(window, "addworkspace.setUpAndOpen", "resumed review")
            try require(awCount("/api/v4/installation/identity-proof", method: "GET") > proofsBefore, "resume re-verifies server identity with a fresh proof")
            evidence.append("relaunch: draft resumed after re-proving the server, review shown again")
            try awPress(window, "addworkspace.setUpAndOpen")
            try await awWait("second workspace opened") { model.selectedWorkspaceBoundary?.workspaceId == two.id }
            try await awWait("sheets closed") { awFind(window, "addworkspace.input") == nil && awFind(window, "workspace.addTower") == nil }
            evidence.append("relaunch: resumed setup approved and opened the second workspace; both sheets closed")
            try await finishAddWorkspaceCheck(evidence, root: root, name: "add-workspace-relaunch-result.json")
            return
        }

        try require(existing.isEmpty, "fresh NStack fixture starts with no workspaces for this account")
        // A1: from the Add workspace sheet. Paste -> one confirmation -> Continue -> workspace list -> auto review -> Set up and open.
        try await awOpenSheet(window, model: model)
        try await paste(code)
        try require(awFind(window, "addworkspace.input") == nil && awHasText(window, "Connecting over"), "confirmation card replaces the entry field and shows the route")
        try require(awFind(window, "addworkspace.setUpAndOpen") == nil, "no setup before Continue")
        try require(awHasText(window, "Server identity"), "confirmation shows short server identity")
        evidence.append("A1 paste parsed locally into one confirmation card (no Check service step); Continue is the single primary action")
        // A3 (FIPS) first, because the confirmation defaults to the code's preferred route.
        let preferred = awHasText(window, "Connecting over FIPS") ? "FIPS" : "HTTPS"
        evidence.append("A3 preferred route preselected by the code: \(preferred)")
        try await awChooseRoute(window, "FIPS")
        try require(awFindRole(window, "AXRadioButton", title: "HTTPS") != nil || preferred == "FIPS", "Connection options offers both advertised routes")
        let httpsBefore = MacInstanceFixture.requests.load().count
        try awPress(window, "addworkspace.continue")
        try await awControl(window, "addworkspace.problem", "FIPS failure card", seconds: 90)
        try require(awHasText(window, "over FIPS"), "FIPS problem names the route")
        try require(awHasText(window, "didn't switch to another route"), "FIPS problem states no automatic fallback")
        try require(awFind(window, "addworkspace.copyFipsReport") != nil, "Copy FIPS report offered at the failed step")
        try require(awHasText(window, "Installed build"), "installed build shown with the FIPS error")
        try require(awFind(window, "addworkspace.useHTTPS") != nil, "explicit Use HTTPS instead offered")
        try require(awFind(window, "addworkspace.tryAgain") != nil, "Try again offered on the FIPS failure")
        try await Task.sleep(for: .seconds(2))
        try require(MacInstanceFixture.requests.load().count == httpsBefore, "no request reached the HTTPS route after the FIPS failure")
        NSPasteboard.general.clearContents()
        try awPress(window, "addworkspace.copyFipsReport")
        let report = NSPasteboard.general.string(forType: .string) ?? ""
        for needle in ["Ambulando FIPS report", "Installed build:", "Peer endpoint: http://", "Endpoint approved for this unlocked session: yes", "Mesh interface:", "Error: MacFipsError", "Fallback: none", "Not available to Ambulando: FIPS daemon status"] {
            try require(report.contains(needle), "FIPS report contains \(needle)")
        }
        print("FIPS_REPORT_BEGIN\n\(report)\nFIPS_REPORT_END")
        evidence.append("A3 real MacFipsTransport failure on this host (no simulated transport for the FIPS route): problem card, Copy FIPS report, installed build; no HTTPS request until the explicit action")
        // A refused signed workspace list maps to an access message with the account, then recovers on Try again (synthetic 403).
        MacInstanceFixture.denyList.save(true)
        try awPress(window, "addworkspace.useHTTPS")
        try await awControl(window, "addworkspace.problem", "denied list problem")
        try require(awHasText(window, "Your account can't list workspaces on instance.example"), "403 on the list reads as an account access problem")
        try require(awHasText(window, String(AddWorkspaceCopy.shortId(owner))), "access problem shows the signed-in account")
        try require(!awHasText(window, "Only the workspace owner") && !awHasText(window, "Only this NStack's admin"), "403 is not mislabelled as an approval or create error")
        try require(awFind(window, "addworkspace.copyFipsReport") == nil, "HTTPS failure does not offer a FIPS report")
        MacInstanceFixture.denyList.save(false)
        try awPress(window, "addworkspace.tryAgain")
        evidence.append("A3 explicit Use HTTPS instead; synthetic 403 on the signed workspace list: 'Your account can't list workspaces' with the account, no approval/create mislabel, no FIPS report on HTTPS; Try again re-verified and recovered")

        // A5: connected account with no workspaces gets the empty state, its account ID and Check again.
        try await awControl(window, "addworkspace.checkAgain", "empty workspace state")
        try require(awHasText(window, "isn't in any workspace yet"), "empty state explains the account has no workspace")
        try require(awHasText(window, String(AddWorkspaceCopy.shortId(owner))), "empty state shows the signed-in account")
        NSPasteboard.general.clearContents()
        try awPress(window, "addworkspace.copyAccount")
        try require(NSPasteboard.general.string(forType: .string) == owner, "Copy my account ID copies the full account")
        evidence.append("A5 empty account: connected, 'isn't in any workspace yet' with the short account, Copy my account ID copied the full npub")
        // Workspaces appear on Check again. Two are created through the live flow's real core connection; the
        // third row's owner is rewritten to another account in fixture responses (synthetic non-owner).
        guard let live = try flow().flow else { throw Failure(description: "live core connection") }
        _ = try await live.create(name: names.1)
        let foreign = try await live.create(name: names.2)
        MacInstanceFixture.foreignOwner.save(foreign.id)
        try awPress(window, "addworkspace.checkAgain")
        try await awControl(window, "addworkspace.row.\(names.1)", "rows after Check again")
        try await awControl(window, "addworkspace.row.\(names.2)", "foreign row after Check again")
        // Creating from the chooser (text entry set through the field's model binding; the Create button is pressed).
        try awPress(window, "addworkspace.showCreate")
        try await awControl(window, "addworkspace.newName", "new workspace field")
        try flow().newName = names.0
        try await awWait("name set") { (try? flow().newName) == names.0 }
        try await awPressWhenReady(window, "addworkspace.create")
        try await awControl(window, "addworkspace.row.\(names.0)", "workspace list")
        try await awWait("status chips") { awHasText(window, "Needs setup") && awHasText(window, "Owner must set up") }
        evidence.append("A5 Check again listed new workspaces; Create a new workspace added one from the chooser; rows show Needs setup / Owner must set up chips")
        let listed = try await live.workspaces()
        guard let one = listed.first(where: { $0.name == names.0 }), let two = listed.first(where: { $0.name == names.1 }) else { throw Failure(description: "listed workspaces") }

        // A6: a workspace owned by someone else is never previewed or approved; the user can ask its owner or go back.
        let previewsForeign = awCount("/installation/preview", method: "POST"), approvalsForeign = awApprovals()
        try awPress(window, "addworkspace.row.\(names.2)")
        try await awControl(window, "addworkspace.copyRequest", "owner-must-set-up card")
        try require(awHasText(window, "Only its owner can do that"), "non-owner explanation")
        try require(awFind(window, "addworkspace.setUpAndOpen") == nil, "no setup action for a non-owner")
        NSPasteboard.general.clearContents()
        try awPress(window, "addworkspace.copyRequest")
        let request = NSPasteboard.general.string(forType: .string) ?? ""
        try require(request.contains(names.2) && request.contains(owner), "owner request names the workspace and the account")
        try require(awCount("/installation/preview", method: "POST") == previewsForeign && awApprovals() == approvalsForeign, "non-owner choice sends no preview or approval")
        try require(model.selectedWorkspaceBoundary?.workspaceId != foreign.id && !model.enabledWorkspaceEntries.contains { $0.workspace.id == foreign.id }, "non-owner workspace is neither enabled nor selected")
        try awPress(window, "addworkspace.another")
        try await awControl(window, "addworkspace.row.\(names.0)", "back to the list")
        MacInstanceFixture.foreignOwner.save(nil)
        evidence.append("A6 synthetic non-owner row: Owner must set up -> explanation, Copy request for owner (workspace + account), 0 previews, 0 approvals, nothing enabled; Choose another workspace returned to the list")

        let previewsBefore = awCount("/installation/preview", method: "POST")
        let approvalsBefore = awApprovals()
        try awPress(window, "addworkspace.row.\(names.0)")
        try await awControl(window, "addworkspace.setUpAndOpen", "automatic review")
        try require(awCount("/installation/preview", method: "POST") == previewsBefore + 1, "review is the one read-only preview")
        try require(awApprovals() == approvalsBefore, "selecting a workspace and reading the review approves nothing")
        try require(awHasText(window, "Adds:") && awHasText(window, "Ambulando will be able to"), "plain-language adds and permissions shown")
        evidence.append("A1 selecting an owner workspace prepared the review automatically (1 read-only preview, 0 approvals) with plain-language adds and permissions")
        try awPress(window, "addworkspace.setUpAndOpen")
        let boundaryOne = try await { () async throws -> WorkspaceBoundary in
            try await awWait("first workspace opened") { model.selectedWorkspaceBoundary?.workspaceId == one.id }
            return model.selectedWorkspaceBoundary!
        }()
        try await awWait("sheets closed") { awFind(window, "addworkspace.input") == nil && awFind(window, "workspace.addTower") == nil }
        try require(awApprovals() == approvalsBefore + 1, "exactly one approval")
        let opened = model.workspaceEntries.first { $0.boundary == boundaryOne }
        try await awWait("runtime validated") { opened?.runtime?.coreRuntime != nil }
        try require(model.enabledWorkspaceEntries.map(\.boundary) == [boundaryOne], "only the chosen workspace is enabled")
        evidence.append("A1 Set up and open: approval -> installation verified -> only the chosen workspace enabled and selected -> both sheets closed, workspace open (no stay on Connect)")

        // A2: first-run Connect with an already installed workspace opens after checks, with no review or approval.
        await model.disconnect()
        try await awWait("first-run connect screen") { model.connection == nil && awFind(window, "addworkspace.input") != nil }
        let approvalsA2 = awApprovals(), previewsA2 = awCount("/installation/preview", method: "POST")
        try await paste(code)
        try await awChooseRoute(window, "HTTPS")
        try awPress(window, "addworkspace.continue")
        try await awControl(window, "addworkspace.row.\(names.0)", "first-run list")
        try await awWait("Ready chip") { awHasText(window, "Ready") }
        try awPress(window, "addworkspace.row.\(names.0)")
        do { try await awWait("installed workspace opened from first run") { model.selectedWorkspaceBoundary?.workspaceId == one.id && model.connection != nil } }
        catch { print("PROBLEM_TECHNICAL \((try? flow().problem?.technical) ?? "none")"); fflush(stdout); throw error }
        try require(awApprovals() == approvalsA2 && awCount("/installation/preview", method: "POST") == previewsA2, "installed workspace opens with no preview or approval")
        try await awWait("first-run screen replaced") { awFind(window, "addworkspace.input") == nil }
        evidence.append("A2 first-run Connect: installed workspace chosen opens after checks with no review or approval, and the shell replaces Connect")

        // A4: interrupt a setup after its review so the second launch can resume it.
        try await awOpenSheet(window, model: model)
        try await paste(code)
        try await awChooseRoute(window, "HTTPS")
        try awPress(window, "addworkspace.continue")
        try await awControl(window, "addworkspace.row.\(names.1)", "second workspace row")
        try awPress(window, "addworkspace.row.\(names.1)")
        try await awControl(window, "addworkspace.setUpAndOpen", "second review")
        try awPress(window, "addworkspace.sheetCancel")
        try await awWait("Add a workspace sheet dismissed", seconds: 10) { awFind(window, "addworkspace.sheetCancel") == nil && awFind(window, "addworkspace.setUpAndOpen") == nil }
        let stored = try await catalog.reader.state(AddWorkspaceDraft.key(account: owner))
        try require(stored.flatMap { AddWorkspaceDraft.decode($0, account: owner) }?.workspaceId == two.id, "interrupted setup stored a resumable draft for this account")
        try await awOpenSheet(window, model: model)
        try await awControl(window, "addworkspace.resume", "resume row")
        try require(awHasText(window, "Continue setting up \(names.1)"), "resume row names the workspace")
        evidence.append("A4 cancelling after review leaves a draft; reopening Add workspace offers 'Continue setting up …' (resumed after relaunch in the second run)")
        try? await Task.sleep(for: .milliseconds(300))
        _ = fixture
        try await finishAddWorkspaceCheck(evidence, root: root, name: "add-workspace-result.json")
    }

    private static func finishAddWorkspaceCheck(_ evidence: [String], root: String, name: String) async throws {
        let report: [String: Any] = ["passed": true, "evidence": evidence, "source_only": true, "MacBook_installed": false,
                                     "simulated": ["fixture signing origin https://instance.example redirected to a loopback real core NStack", "synthetic 403 injected for the signed workspace list", "synthetic non-owner: one workspace's owner rewritten in fixture list/get responses", "new workspace name set through the field's model binding", "none for route choice: chosen through the visible Connection options segments"],
                                     "actual": ["real SwiftUI Add workspace view driven by accessibility presses", "real core NStack (Postgres) for list/create/preview/approve/status", "real MacFipsTransport (grant, mesh interface probe, socket) failure on this host for the FIPS route"]]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: root).appendingPathComponent(name))
        for line in evidence { print("EVIDENCE " + line) }
        print("PASS: Add workspace view driven end to end against the real core fixture")
    }
}
#endif
