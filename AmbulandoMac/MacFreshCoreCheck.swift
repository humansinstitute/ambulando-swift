#if DEBUG
import AppKit
import AmbulandoCore
import Foundation

/// Exercises production discovery, approval and AppModel runtime attachment. Only network I/O is redirected.
extension MacThreadRegression {
    private static func freshWait(_ description: String, seconds: Int = 25, condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure(description: "Timed out waiting for \(description)")
    }
    static func freshCoreCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".test") == true, let fixture = model.fixture,
              let root = ProcessInfo.processInfo.environment["FRESH_SWIFT_FIXTURE_ROOT"],
              root.hasSuffix("/fresh-swift-fixture"), let owner = model.identity.npub,
              let catalog = model.catalogStore else { throw Failure(description: "Owned isolated Test fixture required") }
        print("FRESH_ENABLE_OWNED_APP_FIXTURE " + fixture.directory.path); fflush(stdout)
        let directory = URL(fileURLWithPath: root)
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("fixture.ts").path),
              !FileManager.default.fileExists(atPath: directory.appendingPathComponent("private/state.json").path) else {
            throw Failure(description: "Fixture root must be owned and inactive")
        }
        let process = Process()
        guard let bun = ProcessInfo.processInfo.environment["PATH", default: ""].split(separator: ":").map({ String($0) + "/bun" }).first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { throw Failure(description: "bun missing") }
        process.executableURL = URL(fileURLWithPath: bun)
        process.arguments = [directory.appendingPathComponent("fixture.ts").path, "start"]
        var environment = ProcessInfo.processInfo.environment
        environment["OWNER_NPUB"] = owner
        environment["FRESH_CORE_FIXTURE_OBJECTS"] = "1"
        process.environment = environment
        let log = directory.appendingPathComponent("mac-enabled-process.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log)
        process.standardOutput = output; process.standardError = output
        try process.run()
        defer {
            let stop = Process(); stop.executableURL = process.executableURL
            stop.arguments = [directory.appendingPathComponent("fixture.ts").path, "stop"]
            stop.standardOutput = output; stop.standardError = output
            try? stop.run(); stop.waitUntilExit()
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            try? output.close()
        }
        try await freshWait("owned core fixture", seconds: 60) {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent("ready.json")),
                  let ready = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return (ready["pid"] as? Int) == Int(process.processIdentifier)
        }
        try await freshWait("legacy catalog entry") { !model.workspaceEntries.isEmpty }
        guard let legacy = model.workspaceEntries.first else { throw Failure(description: "Legacy entry missing") }
        model.setWorkspaceEnabled(legacy, true)
        try await freshWait("legacy runtime ready") { legacy.runtime?.validated == true }
        guard let legacyRuntime = legacy.runtime else { throw Failure(description: "Legacy runtime missing") }
        let legacyTarget = ChatTarget(connectionId: legacy.connection.id, workspaceId: legacy.workspace.id, channelId: FixtureTower.generalChannel)
        try await legacyRuntime.store.writer.saveDraft(legacyTarget, Draft(text: "Legacy preserved during fresh setup", mentions: []))
        let flow = try await model.freshCoreConnection(origin: "https://fresh.example")
        try require(try await flow.workspaces().isEmpty, "fresh backend starts empty")
        let workspace = try await flow.create(name: "Enabled native candidate")
        _ = try await flow.select(workspace.id)
        _ = try await flow.review()
        try await flow.cancelReview()
        try require(try await flow.restoreReview() == nil, "cancel never approves")
        let review = try await flow.review()
        let restored = try await flow.restoreReview()
        try require(restored?.phase == .review && restored?.review == review, "exact durable review")
        try await flow.approve(reviewedApprovalSha256: review.approvalSha256)
        try await model.attachApprovedFreshWorkspace(flow: flow, workspace: workspace)
        try await freshWait("fresh catalog entry") { model.workspaceEntries.contains { $0.workspace.id == workspace.id } }
        guard let entry = model.workspaceEntries.first(where: { $0.workspace.id == workspace.id }) else { throw Failure(description: "No fresh entry") }
        model.setWorkspaceEnabled(entry, true)
        try await freshWait("production fresh runtime validates", seconds: 30) { entry.runtime?.coreRuntime != nil && entry.runtime?.validated == true && entry.runtime?.writeActivity.isEnabled == true }
        model.openWorkspace(entry)
        try await freshWait("fresh selected") { model.selectedWorkspaceBoundary == entry.boundary }
        let agentBody = "Run @[Agent](mention:agent:" + owner + ")"
        try require(!model.submit(WriteIntent(kind: .taskComment, targetId: UUID().uuidString.lowercased(), payload: ["body": agentBody]), in: entry.workspace), "fresh agent comment rejected before queueing")
        try require(model.notice?.contains("unavailable") == true, "honest unavailable comment notice")
        guard let runtime = entry.runtime, let core = runtime.coreRuntime else { throw Failure(description: "Typed fallback selected") }
        try require(runtime.writeActivity.isEnabled, "write gate opens only after complete validation")
        let app = await core.app
        let operations = CoreNativeOperations(app: app, store: runtime.store)
        let scope = UUID().uuidString.lowercased(), channel = UUID().uuidString.lowercased()
        _ = try await operations.createScope(id: scope, name: "Enabled scope", mutationId: UUID().uuidString.lowercased())
        _ = try await operations.createChannel(id: channel, name: "Enabled channel", scopeId: scope, mutationId: UUID().uuidString.lowercased())
        let native = TowerAPI(client: TowerClient(origin: try TowerOrigin(entry.boundary.origin), transport: runtime.sync.transport, signer: runtime.sync.identity))
        let nativeScopes = try await native.scopes(workspaceId: workspace.id, appNpub: entry.boundary.appNpub)
        try require(nativeScopes.contains { $0.id == scope }, "production native transport routes fresh reads")
        _ = await runtime.sync.refreshCoreApplication(priority: .visible, force: true)
        try await freshWait("native runtime projects actual fresh rows") {
            (try? await runtime.store.reader.channels(workspaceId: workspace.id))?.contains { $0.id == channel } == true
        }
        let target = ChatTarget(connectionId: entry.connection.id, workspaceId: workspace.id, channelId: channel)
        try await runtime.store.writer.saveDraft(target, Draft(text: "Fresh durable draft", mentions: []))
        let savedMode = try await catalog.reader.state(CoreWorkspaceMode.key(entry.boundary))
        let reopened = try LocalStore(directory: URL(fileURLWithPath: catalog.path).deletingLastPathComponent())
        try require(try await reopened.reader.state(CoreWorkspaceMode.key(entry.boundary)) == savedMode, "mode survives SQLite reopen")
        // Simulate a closed runtime while retaining its catalog/partition, then use the production restore constructor.
        entry.enabled = false
        await runtime.pause()
        entry.runtime = nil
        model.setWorkspaceEnabled(entry, true)
        try await freshWait("fresh restored through production mode", seconds: 30) { entry.runtime?.coreRuntime != nil && entry.runtime?.validated == true && entry.runtime?.writeActivity.isEnabled == true }
        try require(try await entry.runtime!.store.reader.draft(target)?.text == "Fresh durable draft", "fresh draft retained on runtime reopen")
        // Persist a mismatched mode, then let the production constructor reject it without typed fallback.
        entry.enabled = false
        await entry.runtime?.pause()
        entry.runtime = nil
        var mode = try JSONSerialization.jsonObject(with: Data(savedMode!.utf8)) as! [String: Any]
        mode["manifestSha256"] = String(repeating: "0", count: 64)
        try await catalog.writer.setState(CoreWorkspaceMode.key(entry.boundary), String(decoding: JSONSerialization.data(withJSONObject: mode), as: UTF8.self))
        model.setWorkspaceEnabled(entry, true)
        try await freshWait("production mismatch rejection") { model.notice?.contains("needs an app storage update") == true }
        try require(entry.runtime == nil, "mismatched mode cannot fall back to legacy runtime")
        try require(try await runtime.store.reader.draft(target)?.text == "Fresh durable draft", "mismatch preserves fresh draft")
        try await catalog.writer.setState(CoreWorkspaceMode.key(entry.boundary), savedMode)
        try require(legacy.runtime === legacyRuntime && legacyRuntime.coreRuntime == nil, "legacy runtime unchanged")
        try require(try await legacyRuntime.store.reader.draft(legacyTarget)?.text == "Legacy preserved during fresh setup", "legacy draft unchanged")
        try require(CoreApplicationSchema.clientRoutingEnabled, "production candidate literal enabled")
        let report: [String: Any] = ["passed": true, "production_default_bundle": true, "discovery_create_cancel_review_approve": true,
            "production_AppModel_attachment": true, "native_runtime_rows": true, "persisted_mode_reopen": true,
            "mismatch_no_legacy_fallback": true, "legacy_runtime_and_drafts_preserved": true, "manifest": CoreApplicationSchema.bundledSHA256,
            "source_only": true, "Pete_MacBook_tested": false]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("tmp/docs/handoffs/fresh-core-mac-enabled-native.json"))
        _ = fixture; _ = window
    }
}

/// The only extra fixture route is exact fresh.example to the explicitly owned loopback fixture.
enum MacFreshCoreFixture {
    static func response(_ original: URLRequest) async throws -> (Data, HTTPURLResponse)? {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".test") == true,
              ProcessInfo.processInfo.arguments.contains("-AmbulandoMacFreshCoreCheck"), original.url?.host == "fresh.example",
              let root = ProcessInfo.processInfo.environment["FRESH_SWIFT_FIXTURE_ROOT"], root.hasSuffix("/fresh-swift-fixture") else { return nil }
        let ready = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent("ready.json"))) as! [String: Any]
        guard let port = ready["port"] as? Int else { throw URLError(.cannotConnectToHost) }
        var request = original
        var url = URLComponents(url: original.url!, resolvingAgainstBaseURL: false)!
        url.scheme = "http"; url.host = "127.0.0.1"; url.port = port; request.url = url.url!
        return try await URLSessionTransport().send(request)
    }
}
#endif
