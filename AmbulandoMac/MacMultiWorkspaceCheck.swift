#if DEBUG
import AppKit
import AmbulandoCore
import Foundation

extension MacThreadRegression {
    /// Exercises the real Mac model/window against Test-only local fixtures. No remote Tower or user credentials.
    static func multiWorkspaceCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".test") == true,
              let fixture = model.fixture,
              let output = ProcessInfo.processInfo.environment["AMBULANDO_MAC_MULTI_WORKSPACE_REPORT"],
              output.hasPrefix(FileManager.default.currentDirectoryPath + "/tmp/docs/handoffs/") else {
            throw Failure(description: "Multi-workspace check requires the separate Test app and an ignored handoff report path")
        }
        let started = ContinuousClock.now
        var checks: [String] = []
        try await multiWait("both available fixture workspaces") { model.workspaceEntries.count >= 2 }
        guard let studio = model.workspaceEntries.first(where: { $0.workspace.label == "Studio (sample)" && $0.connection.origin == FixtureEnvironment.origin }),
              let lab = model.workspaceEntries.first(where: { $0.workspace.label == "Lab (sample)" && $0.connection.origin == FixtureEnvironment.origin }) else {
            throw Failure(description: "Missing Studio and Lab sample entries")
        }
        if ProcessInfo.processInfo.environment["AMBULANDO_WORKSPACE_PHASE"] == "relaunch" {
            let secondOrigin = "https://fixture-second.ambulando.invalid"
            try await multiWait("restored second-Tower focus") {
                model.selectedWorkspaceBoundary?.origin == secondOrigin && model.navigation.loaded
            }
            try require(lab.enabled && !studio.enabled, "enabled choices survive real process relaunch")
            guard let runtime = lab.runtime,
                  let channel = lab.navigation.groups.flatMap(\.channels).first else {
                throw Failure(description: "Missing relaunched cached Lab")
            }
            let target = ChatTarget(connectionId: lab.connection.id, workspaceId: lab.workspace.id, channelId: channel.id)
            try require(try await runtime.store.reader.draft(target)?.text == "Lab retained sample draft", "draft survives real process relaunch")
            guard let action = WorkspaceFooter.actions(model: model, choose: {}, manage: {}).first(where: { $0.title == lab.workspace.label }) else {
                throw Failure(description: "Missing relaunched Lab menu action")
            }
            action.perform?()
            try await multiWait("offline cached focus after relaunch") {
                model.selectedWorkspaceBoundary == lab.boundary && model.navigation.loaded && !model.navigation.value.groups.isEmpty
            }
            let report: [String: Any] = ["result": "passed", "checks": ["real offline process relaunch restores focus, enabled choices and isolated draft; direct switch exposes cached navigation"],
                "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"]
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: output), options: .atomic)
            return
        }
        model.sceneDidBecomeActive()
        model.setWorkspaceEnabled(studio, true)
        await model.activateWorkspace(studio)
        model.setWorkspaceEnabled(lab, true)
        try await multiWait("both workspace navigation snapshots") {
            studio.enabled && lab.enabled && studio.navigation.loaded && lab.navigation.loaded
                && !studio.navigation.groups.isEmpty && !lab.navigation.groups.isEmpty
                && studio.runtime?.validated == true && lab.runtime?.validated == true
        }
        try require(model.selectedWorkspaceBoundary == studio.boundary,
                    "enabling Lab must keep Studio focused")
        try require(!model.navigation.value.groups.flatMap(\.channels).contains { channel in
            lab.navigation.groups.flatMap(\.channels).contains { $0.id == channel.id }
        }, "focused sidebar does not expose second workspace channels before switching")
        let switchActions = WorkspaceFooter.actions(model: model, choose: {}, manage: {})
        try require(switchActions.contains { $0.title == lab.workspace.label },
                    "enabled second workspace has no direct switch entry; its channels cannot be reached from workspace button")
        guard let studioRuntime = studio.runtime, let labRuntime = lab.runtime,
              let studioChannel = studio.navigation.groups.flatMap(\.channels).first,
              let labChannel = lab.navigation.groups.flatMap(\.channels).first else {
            throw Failure(description: "Missing isolated runtimes and channels")
        }
        try require(studioRuntime.store.path != labRuntime.store.path, "workspace stores use distinct boundaries")
        checks.append("both enabled workspaces materialize independent navigation")
        let menu = NativeMessageActions.Coordinator(items: switchActions).makeMenu(switchActions)
        try require(menu.items.prefix(2).map(\.title) == model.enabledWorkspaceEntries.map { $0.workspace.label },
                    "native menu starts with every enabled workspace")
        try require(menu.items.filter { $0.state == .on }.map(\.title) == [studio.workspace.label],
                    "native menu marks only the active workspace")
        try require(menu.items[2].isSeparatorItem, "management controls follow workspace list")
        var switchTimings: [Double] = []
        for offline in [false, true] {
            fixture.tower.offline = offline
            for entry in [lab, studio, lab, studio] {
                let began = ContinuousClock.now
                let currentActions = WorkspaceFooter.actions(model: model, choose: {}, manage: {})
                guard let index = model.enabledWorkspaceEntries.firstIndex(where: { $0.boundary == entry.boundary }) else {
                    throw Failure(description: "Missing direct workspace action")
                }
                let coordinator = NativeMessageActions.Coordinator(items: currentActions)
                let currentMenu = coordinator.makeMenu(currentActions)
                withExtendedLifetime(coordinator) { currentMenu.performActionForItem(at: index) }
                try await multiWait("footer selects exact cached workspace navigation") {
                    model.selectedWorkspaceBoundary == entry.boundary && model.navigation.loaded
                        && model.navigation.value.workspaceId == entry.workspace.id
                        && model.navigation.value.groups == entry.navigation.groups
                }
                let duration = began.duration(to: .now)
                let milliseconds = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
                switchTimings.append(milliseconds)
                try require(milliseconds < 1500, "cached footer switch waits for network: \(milliseconds)ms")
                guard let group = entry.navigation.groups.first(where: { !$0.isDirectMessages && !$0.channels.isEmpty }),
                      let channel = group.channels.first else { throw Failure(description: "Missing fixture scope/channel") }
                await settle()
                try press(window, "sidebar.collapse." + group.scope.name)
                await settle()
                try require(find(window, "sidebar.channel." + entry.navigation.label(channel)) != nil,
                            "focused workspace exposes its actual cached channel")
                try press(window, "sidebar.channel." + entry.navigation.label(channel))
                try require(model.context.channelId == channel.id && model.selectedWorkspaceBoundary == entry.boundary,
                            "native channel press routes within selected boundary")
                try require(WorkspaceFooter.actions(model: model, choose: {}, manage: {}).filter(\.selected).map(\.title) == [entry.workspace.label],
                            "active indicator follows direct selection")
            }
        }
        fixture.tower.offline = false
        checks.append("real native menu and footer actions switch A–B–A with correct scopes/channels online and offline; no network wait")

        try await multiWait("both foreground streams") {
            let first = await studioRuntime.stream.isRunning
            let second = await labRuntime.stream.isRunning
            return first && second
        }
        checks.append("both foreground fixture event streams remain live")
        let studioTarget = ChatTarget(connectionId: studio.connection.id, workspaceId: studio.workspace.id, channelId: studioChannel.id)
        let labTarget = ChatTarget(connectionId: lab.connection.id, workspaceId: lab.workspace.id, channelId: labChannel.id)
        try await studioRuntime.store.writer.saveDraft(studioTarget, Draft(text: "Studio retained sample draft", mentions: []))
        try await labRuntime.store.writer.saveDraft(labTarget, Draft(text: "Lab retained sample draft", mentions: []))
        model.openWorkspace(lab, context: WorkContext(scopeId: labChannel.scopeId, channelId: labChannel.id))
        try await multiWait("Lab exact context") { model.selectedWorkspaceBoundary == lab.boundary && model.context.channelId == labChannel.id }
        try require(studio.enabled && studioRuntime.activity.isEnabled, "viewing Lab does not pause Studio")
        let firstStream = await studioRuntime.stream.isRunning
        try require(firstStream, "offscreen Studio stream stays live")
        model.openWorkspace(studio, context: WorkContext(scopeId: studioChannel.scopeId, channelId: studioChannel.id))
        try await multiWait("Studio exact context") { model.selectedWorkspaceBoundary == studio.boundary && model.context.channelId == studioChannel.id }
        let studioDraft = try await studioRuntime.store.reader.draft(studioTarget)
        let labDraft = try await labRuntime.store.reader.draft(labTarget)
        try require(studioDraft?.text == "Studio retained sample draft" && labDraft?.text == "Lab retained sample draft", "switching preserves both captured drafts")
        checks.append("exact workspace routing preserves both drafts and offscreen live sync")
        // Deliberately overlap restores: no intermediate wait allows a stale A/B continuation to overwrite the final A.
        let studioContext = WorkContext(scopeId: studioChannel.scopeId, channelId: studioChannel.id)
        let labContext = WorkContext(scopeId: labChannel.scopeId, channelId: labChannel.id)
        model.openWorkspace(studio, context: studioContext)
        model.openWorkspace(lab, context: labContext)
        model.openWorkspace(studio, context: studioContext)
        await settle(); await settle()
        try require(model.selectedWorkspaceBoundary == studio.boundary && model.context == studioContext,
                    "rapid A→B→A switching preserves the final exact account/workspace/channel")
        checks.append("rapid A→B→A navigation rejects stale restore callbacks")
        let studioUpdate = "Studio concurrent fixture update " + UUID().uuidString
        let labUpdate = "Lab concurrent fixture update " + UUID().uuidString
        fixture.tower.postAsMember(channel: studioChannel.id, body: studioUpdate, workspaceId: studio.workspace.id)
        fixture.tower.postAsMember(channel: labChannel.id, body: labUpdate, workspaceId: lab.workspace.id)
        let updateStarted = ContinuousClock.now
        try await multiWait("both streamed fixture messages while Studio is viewed") {
            let first = try? await studioRuntime.store.reader.latestMessages(workspaceId: studio.workspace.id, channelId: studioChannel.id, limit: 30)
            let second = try? await labRuntime.store.reader.latestMessages(workspaceId: lab.workspace.id, channelId: labChannel.id, limit: 30)
            return first?.contains(where: { $0.body == studioUpdate }) == true && second?.contains(where: { $0.body == labUpdate }) == true
        }
        let updateLatency = updateStarted.duration(to: .now)
        try require(model.selectedWorkspaceBoundary == studio.boundary, "updates do not move the viewed workspace")
        checks.append("both workspace stores receive new event-driven messages while only Studio is viewed")
        model.toggleWorkspaceCollapsed(lab)
        await settle()
        try require(lab.collapsed && lab.enabled && labRuntime.activity.isEnabled, "collapse is visual")
        try require(find(window, "sidebar.home") != nil, "native focused navigation renders Home")
        checks.append("native stacked navigation and visual collapse retain enabled lifecycle")
        model.toggleWorkspaceCollapsed(lab)
        model.setWorkspaceEnabled(lab, false)
        try await multiWait("Lab paused independently") {
            let stopped = !(await labRuntime.stream.isRunning)
            return stopped && !labRuntime.activity.isEnabled && studioRuntime.activity.isEnabled
        }
        try require((try await labRuntime.store.reader.draft(labTarget))?.text == "Lab retained sample draft", "pause preserves cached Lab draft")
        checks.append("pausing Lab stops only its stream and preserves its draft")
        let pausedUpdate = "Lab paused fixture update " + UUID().uuidString
        let continuingUpdate = "Studio still live fixture update " + UUID().uuidString
        fixture.tower.postAsMember(channel: labChannel.id, body: pausedUpdate, workspaceId: lab.workspace.id)
        fixture.tower.postAsMember(channel: studioChannel.id, body: continuingUpdate, workspaceId: studio.workspace.id)
        try await multiWait("Studio receives updates while Lab is paused") {
            let rows = try? await studioRuntime.store.reader.latestMessages(workspaceId: studio.workspace.id, channelId: studioChannel.id, limit: 30)
            return rows?.contains(where: { $0.body == continuingUpdate }) == true
        }
        let pausedRows = try await labRuntime.store.reader.latestMessages(workspaceId: lab.workspace.id, channelId: labChannel.id, limit: 30)
        try require(!pausedRows.contains(where: { $0.body == pausedUpdate }), "paused Lab does not apply new events")
        checks.append("paused workspace suppresses new event fetches while another continues updating")
        model.setWorkspaceEnabled(studio, false)
        try await multiWait("empty selection") { model.enabledWorkspaceEntries.isEmpty && model.selectedWorkspace == nil }
        await settle()
        try require(model.store == nil && model.writes == nil && model.outbox == nil,
                    "final pause exposes no selected store or write services")
        try require(find(window, "workspace.empty.choose") != nil, "Mac presents the workspace selection empty state")
        let catalog = try LocalStore(directory: ProductionStorage.storeDirectory(fixture.directory))
        let preferenceKey = "native.workspace-preferences.v1:" + WorkspaceBoundary.digest([studio.connection.signerNpub])
        try await multiWait("durable empty enabled list") {
            guard let encoded = try? await catalog.reader.state(preferenceKey),
                  let preferences = try? JSONDecoder().decode(WorkspacePreferences.self, from: Data(encoded.utf8)) else { return false }
            return preferences.enabled.isEmpty
        }
        checks.append("final pause shows empty state and persists an intentional empty enabled list")
        model.setWorkspaceEnabled(lab, true)
        try await multiWait("Lab resumes saved navigation") { model.selectedWorkspaceBoundary == lab.boundary && labRuntime.validated }
        let resumedDraft = try await labRuntime.store.reader.draft(labTarget)
        try require(resumedDraft?.text == "Lab retained sample draft", "resume preserves Lab draft")
        try await multiWait("Lab catches up the update emitted while paused") {
            let rows = try? await labRuntime.store.reader.latestMessages(workspaceId: lab.workspace.id, channelId: labChannel.id, limit: 30)
            return rows?.contains(where: { $0.body == pausedUpdate }) == true
        }
        checks.append("re-enable restores local navigation, validates access, catches up paused events and preserves draft")
        let activeA = lab.boundary
        let secondOrigin = "https://fixture-second.ambulando.invalid"
        try await menuAction(window, title: "Add NStack connection…", button: "sidebar.workspace")
        try await multiWait("Add NStack sheet") {
            guard let sheet = window.attachedSheet else { return false }
            return find(sheet, "addworkspace.input") != nil
        }
        guard let presenter = window.attachedSheet, let flow = AddWorkspaceFlow.current else {
            throw Failure(description: "Missing Add NStack flow")
        }
        flow.input = secondOrigin
        await settle()
        try press(presenter, "addworkspace.continue")
        try await multiWait("encrypted creation option in the same sheet") {
            window.attachedSheet === presenter && find(presenter, "addworkspace.createEncrypted") != nil
        }
        try await multiWait("second Tower workspace listing") { model.workspaceEntries.contains { $0.connection.origin == secondOrigin } }
        try require(model.selectedWorkspaceBoundary == activeA, "pending Tower B never retargets active Tower A")
        try require(model.pendingTowerWorkspaceChoice == secondOrigin, "pending Tower B stays explicit")
        try press(presenter, "addworkspace.done")
        try await multiWait("Done dismisses Add NStack") { window.attachedSheet == nil }
        checks.append("Add NStack stays mounted during pending discovery and Done preserves focus")
        try require(model.pendingTowerWorkspaceChoice == nil && model.selectedWorkspaceBoundary == activeA, "cancel preserves active A")
        await model.connectDiscoveredTower("https://unknown.fixture.invalid")
        try require(model.pendingTowerWorkspaceChoice == nil && model.selectedWorkspaceBoundary == activeA, "failed descriptor preserves active A")
        let late = Task { @MainActor in await model.connectDiscoveredTower(secondOrigin) }
        try await multiWait("delayed pending Tower request") { model.pendingTowerWorkspaceChoice == secondOrigin }
        model.cancelPendingTowerSelection()
        await late.value
        try require(model.pendingTowerWorkspaceChoice == nil && model.selectedWorkspaceBoundary == activeA, "late descriptor cannot revive cancelled B")
        checks.append("cancel, descriptor failure and a late pending epoch preserve active A")
        await model.connectDiscoveredTower(secondOrigin)
        guard let second = model.workspaceEntries.first(where: { $0.connection.origin == secondOrigin && $0.workspace.id == studio.workspace.id }) else {
            throw Failure(description:"Missing second Tower workspace with duplicate UUID")
        }
        await model.refreshPendingTowerWorkspaces()
        model.choosePendingWorkspace(second)
        try await multiWait("captured second Tower workspace selection") { model.selectedWorkspaceBoundary == second.boundary }
        try require(model.pendingTowerWorkspaceChoice == nil, "explicit B choice completes pending step")
        try require(second.runtime?.store.path != labRuntime.store.path, "two Tower stores remain isolated even with repeated workspace UUIDs")
        try require((try await labRuntime.store.reader.draft(labTarget))?.text == "Lab retained sample draft", "Tower B selection preserves Tower A draft")
        try await multiWait("durable second Tower selection") {
            let selected = try? await catalog.reader.state("selected.connection")
            return selected == second.connection.id
        }
        checks.append("Tower-first discovery keeps A active while B is pending, refreshes B, selects captured B with duplicate workspace UUIDs and preserves A draft")
        let elapsed = Double(started.duration(to: .now).components.attoseconds) / 1e18 + Double(started.duration(to: .now).components.seconds)
        let report: [String: Any] = ["result": "passed", "scope": "Mac Test app with in-process Tower fixtures; no live multi-Tower or device verification",
                                     "checks": checks, "elapsedSeconds": elapsed,
                                     "cachedFooterSwitchMs": switchTimings,
                                     "concurrentFixtureUpdateLatencyMs": Double(updateLatency.components.seconds) * 1000 + Double(updateLatency.components.attoseconds) / 1e15,
                                     "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: output), options: .atomic)
        print("MULTI_WORKSPACE_REPORT \(output)")
    }

    /// Reproduces the read-validated / write-paused state produced by a locked background
    /// resume, using only the separate Test app's synthetic identity and Tower.
    static func writeResumeCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".test") == true, model.fixture != nil,
              let output = ProcessInfo.processInfo.environment["AMBULANDO_MAC_WRITE_RESUME_REPORT"],
              output.hasPrefix(FileManager.default.currentDirectoryPath + "/tmp/docs/handoffs/") else {
            throw Failure(description: "Write-resume check requires the isolated Test app and ignored report path")
        }
        try await multiWait("enabled fixture workspace") { model.enabledWorkspaceEntries.first?.runtime?.validated == true }
        guard let entry = model.enabledWorkspaceEntries.first, let runtime = entry.runtime,
              let channel = entry.navigation.groups.flatMap(\.channels).first else {
            throw Failure(description: "Missing validated fixture workspace")
        }
        try require(model.isUnlocked, "synthetic identity is unlocked")
        let target = ChatTarget(connectionId: entry.connection.id, workspaceId: entry.workspace.id, channelId: channel.id)
        let marker = "Write-resume fixture " + UUID().uuidString
        var checks: [String] = []
        // Recreate a read-only background validation: reads stay active, the write gate is closed.
        runtime.writeActivity.pause()
        let first = try await runtime.outbox.send(text: marker + " first", mentions: [], target: target,
                                                  connection: entry.connection, workspace: entry.workspace)
        let second = try await runtime.outbox.send(text: marker + " second", mentions: [], target: target,
                                                   connection: entry.connection, workspace: entry.workspace)
        await runtime.engine.waitUntilIdle()
        try require(first != nil && second != nil, "messages are durably queued")
        let pending = try await runtime.store.reader.outbox(connectionId: entry.connection.id, signerNpub: entry.connection.signerNpub)
        try require(pending.contains { $0.id == first?.id } && pending.contains { $0.id == second?.id }, "closed write gate keeps both messages")
        try require(runtime.validated && runtime.activity.isEnabled && !runtime.writeActivity.isEnabled, "read sync remains validated while sends wait")
        checks.append("both messages remain durable when write gate is closed but reads are validated")
        await model.resumeWorkspace(entry)
        try await multiWait("queued sends resume without another network event") {
            let pending = try? await runtime.store.reader.outbox(connectionId: entry.connection.id, signerNpub: entry.connection.signerNpub)
            return pending?.contains { $0.id == first?.id || $0.id == second?.id } == false
        }
        let sent = try await runtime.store.reader.latestMessages(workspaceId: entry.workspace.id, channelId: channel.id, limit: 100)
        try require(sent.filter { $0.body == marker + " first" }.count == 1 && sent.filter { $0.body == marker + " second" }.count == 1,
                    "resumed requests are acknowledged exactly once")
        checks.append("resume opens write gate and automatically acknowledges both messages once")
        let lease = try runtime.writeActivity.lease()
        await model.resumeWorkspace(entry)
        try runtime.writeActivity.check(lease)
        checks.append("already writable resume preserves the active write generation")
        // Unlock can arrive while a read-only startup is still finishing. A waiter must
        // reevaluate the write gate after startup, rather than returning unconditionally.
        runtime.writeActivity.pause()
        runtime.starting = Task { @MainActor in try? await Task.sleep(for: .milliseconds(100)) }
        let third = try await runtime.store.writer.enqueueSend(target: target, origin: entry.connection.origin,
                    signerNpub: entry.connection.signerNpub, appNpub: entry.workspace.appNpub,
                    body: marker + " after-start", mentions: [])
        await model.resumeWorkspace(entry)
        try await multiWait("write resume after awaiting read startup") {
            (try? await runtime.store.reader.outboxItem(id: third.id)) == nil
        }
        try require(runtime.writeActivity.isEnabled, "write gate reopened after startup waiter")
        checks.append("unlock waiting for startup rechecks gate and drains pending send")
        await model.lock()
        await model.resumeWorkspace(entry)
        try require(!model.isUnlocked && !runtime.writeActivity.isEnabled, "locked identity never reopens writes")
        let locked = try await runtime.store.writer.enqueueSend(target: target, origin: entry.connection.origin,
                    signerNpub: entry.connection.signerNpub, appNpub: entry.workspace.appNpub,
                    body: marker + " locked", mentions: [])
        await runtime.outbox.kick(entry.connection, force: true)
        try require(try await runtime.store.reader.outboxItem(id: locked.id) != nil, "locked send remains durable")
        await model.unlock(pin: FixtureEnvironment.pin)
        try await multiWait("explicit unlock resumes locked queue") {
            (try? await runtime.store.reader.outboxItem(id: locked.id)) == nil
        }
        checks.append("lock keeps write authority closed and explicit unlock drains its retained message")
        let report: [String: Any] = ["result": "passed", "checks": checks,
            "scope": "Shared native AppModel with isolated Mac Test fixtures; no user account or live server",
            "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: output), options: .atomic)
    }

    static func writeStartupRetryCheck(model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", let fixture = model.fixture else {
            throw Failure(description: "Write startup check requires isolated Test fixtures")
        }
        try await multiWait("ready fixture writes") { model.enabledWorkspaceEntries.first?.runtime?.writeActivity.isEnabled == true }
        guard let entry = model.enabledWorkspaceEntries.first, let runtime = entry.runtime,
              let channel = entry.navigation.groups.flatMap(\.channels).first else { throw Failure(description: "Missing fixture runtime") }
        await runtime.starting?.value
        await runtime.engine.waitUntilIdle()
        let target = ChatTarget(connectionId: entry.connection.id, workspaceId: entry.workspace.id, channelId: channel.id)
        let marker = "Startup recovery " + UUID().uuidString
        let retained = try await runtime.store.writer.enqueueSend(target: target, origin: entry.connection.origin,
            signerNpub: entry.connection.signerNpub, appNpub: entry.workspace.appNpub, body: marker + " retained", mentions: [])
        runtime.writeActivity.pause()
        runtime.validated = false
        let missingResource = ProcessInfo.processInfo.arguments.contains("-AmbulandoMacMissingResourceStartupCheck")
        let unreadable = ProcessInfo.processInfo.arguments.contains("-AmbulandoMacCatchUpFailureStartupCheck")
        let accessLost = ProcessInfo.processInfo.arguments.contains("-AmbulandoMacAccessLostStartupCheck")
        if accessLost {
            await runtime.pause()
            fixture.tower.denyEvents = true
        } else if unreadable {
            await runtime.pause()
            fixture.tower.emitUnreadableResource(workspace: entry.workspace.id, channel: channel.id, type: "task")
        } else if missingResource {
            await runtime.pause()
            fixture.tower.emitMissingResource(workspace: entry.workspace.id, channel: channel.id, type: "task")
            fixture.tower.emitMissingResource(workspace: entry.workspace.id, channel: channel.id, type: "thread")
            fixture.tower.postAsMember(channel: channel.id, body: marker + " incoming")
        } else { fixture.tower.offline = true }
        await model.resumeWorkspace(entry)
        if accessLost {
            try require(!runtime.writeActivity.isEnabled && !runtime.accessValidated && !runtime.validated, "authority lost during catch-up re-fences sends")
            let held = try await runtime.outbox.send(text: marker, mentions: [], target: target, connection: entry.connection, workspace: entry.workspace)
            try await Task.sleep(for: .seconds(2))
            let stuck = try await runtime.store.reader.outboxItem(id: held?.id ?? "")
            try require(stuck != nil && !runtime.writeActivity.isEnabled, "send stays durable and unsent after authority loss")
            try require(stuck?.state == .queued && stuck?.lastCode == OutboxSender.waitingCode, "gated send says it is waiting instead of an unexplained Sending: \(String(describing: stuck?.lastCode))")
            let state = await model.workspaceStateText()
            try require(state.contains("access=pending data=pending") && state.contains("writes=fenced") && state.contains("unsent[queued=1"), "diagnostics report fenced state: \(state)")
            print("PASS: authority lost after discovery fences writes again; sends stay durable and unsent"); return
        }
        if unreadable {
            try require(!runtime.validated && runtime.writeActivity.isEnabled, "catch-up failure leaves reads unvalidated but sends open")
            let state = await model.workspaceStateText()
            try require(state.contains("access=verified data=pending") && state.contains("writes=open") && state.contains("stage=catch-up http=400 code=validation_error"),
                        "diagnostics separate authorization-ready from data-caught-up and name the failure: \(state)")
        }
        if !missingResource && !unreadable { try require(!runtime.writeActivity.isEnabled && runtime.activity.isEnabled, "failed validation leaves read lifecycle active and writes fenced") }
        fixture.tower.offline = false
        let item = try await runtime.outbox.send(text: marker, mentions: [], target: target,
                                                connection: entry.connection, workspace: entry.workspace)
        guard let item else { throw Failure(description: "Send was not durably enqueued") }
        let composer = ComposerModel(target: target, store: runtime.store)
        runtime.uploads.attach(composer)
        guard let png = FixtureTower.samplePNG() else { throw Failure(description: "Missing synthetic image") }
        let provider = NSItemProvider()
        provider.suggestedName = "startup-recovery.png"
        provider.registerDataRepresentation(forTypeIdentifier: "public.png", visibility: .all) { completion in
            completion(png, nil); return nil
        }
        composer.text = "Retained draft " + runtime.uploads.paste([provider], target: target, appNpub: entry.workspace.appNpub, context: "message").joined()
        try await Task.sleep(for: .seconds(5))
        let pending = try await runtime.store.reader.outboxItem(id: item.id)
        try require(pending == nil, "outgoing text stranded after one transient startup failure: state=\(String(describing: pending?.state)), gate=\(runtime.writeActivity.isEnabled)")
        try require(try await runtime.store.reader.outboxItem(id: retained.id) == nil, "pre-existing unsent message is acknowledged after validation")
        try require(runtime.writeActivity.isEnabled, "automatic startup recovery reopens validated write services")
        if missingResource {
            let messages = try await runtime.store.reader.latestMessages(workspaceId: entry.workspace.id, channelId: channel.id, limit: 100)
            try require(messages.contains { $0.body == marker + " incoming" }, "valid incoming discussion after missing-resource events materializes")
        }
        for upload in runtime.uploads.uploads(for: target) where upload.retryable { runtime.uploads.retry(upload.id) }
        try await multiWait("retained image retries through prepare/upload/complete") { composer.text.contains("storage://") }
        try require(composer.text.hasPrefix("Retained draft "), "upload recovery preserves unsent text")
        try await multiWait("recovered image remains in durable unsent draft") { (try? await runtime.store.reader.draft(target))?.text == composer.text }
        runtime.uploads.detach(composer)
        if unreadable { print("PASS: unreadable catch-up record does not strand durable sends or image upload"); return }
        print("PASS: transient native startup failure recovers durable send and retained image upload/draft without network notification or manual refresh")
    }

    private static func multiWait(_ description: String, condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(25)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure(description: "Timed out waiting for \(description)")
    }
}
#endif
