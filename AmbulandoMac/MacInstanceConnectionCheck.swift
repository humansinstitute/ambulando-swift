#if DEBUG
import AppKit
import AmbulandoCore
import Foundation

/// Test-app-only socket substitution; all locator/proof parsing, signing and setup use production code.
enum MacInstanceFixture {
    static let proofDelay = MacRegressionMemory<Bool>()
    static let deny = MacRegressionMemory<Bool>()
    /// Add workspace check only: workspace id whose listed owner is rewritten to another account (synthetic non-owner).
    static let foreignOwner = MacRegressionMemory<String>()
    /// Add workspace check only: the app's real FIPS transport, so `.fips` requests use its grants, interface and errors.
    static let fips = MacRegressionMemory<MacFipsTransport>()
    /// Add workspace check only: refuse the signed workspace list with 403 (synthetic account-access denial).
    static let denyList = MacRegressionMemory<Bool>()
    static let foreignNpub = NostrKeys.npub(publicKeyHex: SHA256Hex.of("ambulando-add-workspace-foreign-owner"))!
    final class RequestLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [URLRequest] = []
        func record(_ request: URLRequest) { lock.withLock { values.append(request) } }
        func load() -> [URLRequest] { lock.withLock { values } }
    }
    static let requests = RequestLog()
    static func response(_ original: URLRequest) async throws -> (Data, HTTPURLResponse)? {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".test") == true,
              (ProcessInfo.processInfo.arguments.contains("-AmbulandoMacInstanceConnectionCheck") || ProcessInfo.processInfo.arguments.contains("-AmbulandoMacAddWorkspaceCheck")),
              let root = ProcessInfo.processInfo.environment["INSTANCE_SWIFT_FIXTURE_ROOT"],
              root.hasPrefix(FileManager.default.currentDirectoryPath + "/tmp/docs/handoffs/instance-qr-backend-"),
              let url = original.url else { return nil }
        let ready = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent("ready.json"))) as! [String: Any]
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacAddWorkspaceCheck"), url.host?.hasSuffix(".fips") == true, let fips = fips.load() {
            return try await fips.send(original)
        }
        let origin = ready["signing_origin"] as! String
        guard url.absoluteString.hasPrefix(origin + "/") else { return nil }
        requests.record(original)
        if url.path == "/api/v4/installation/identity-proof" {
            if proofDelay.load() == true { try await Task.sleep(for: .milliseconds(350)) }
            if deny.load() == true { return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!) }
        }
        if denyList.load() == true, original.httpMethod ?? "GET" == "GET", url.path == "/api/v5/workspaces" {
            return (Data(#"{"code":"forbidden"}"#.utf8), HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!)
        }
        var redirected = original
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        c.scheme = "http"; c.host = "127.0.0.1"; c.port = ready["port"] as? Int
        redirected.url = c.url!
        var (data, response) = try await URLSessionTransport().send(redirected)
        if let foreign = foreignOwner.load(), original.httpMethod ?? "GET" == "GET", url.path == "/api/v5/workspaces" || url.path == "/api/v5/workspaces/" + foreign {
            data = try rewriteOwner(data, workspaceId: foreign, service: ready["service_npub"] as! String)
        }
        return (data, HTTPURLResponse(url: url, statusCode: response.statusCode, httpVersion: nil, headerFields: nil)!)
    }
}

extension MacInstanceFixture {
    /// Rewrites one workspace's owner (and its derived namespace, so the row stays well formed) in list/get bodies.
    static func rewriteOwner(_ data: Data, workspaceId: String, service: String) throws -> Data {
        guard var body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return data }
        func fix(_ row: [String: Any]) throws -> [String: Any] {
            guard row["workspace_id"] as? String == workspaceId else { return row }
            var row = row
            let identity = try CoreJSON.array(["nstack-workspace-v1", service, foreignNpub, workspaceId].map(CoreJSON.string)).canonicalData()
            row["workspace_owner_npub"] = foreignNpub
            row["workspace_service_npub"] = NostrKeys.npub(publicKeyHex: SHA256Hex.of(identity))
            return row
        }
        if let rows = body["workspaces"] as? [[String: Any]] { body["workspaces"] = try rows.map(fix) }
        if let row = body["workspace"] as? [String: Any] { body["workspace"] = try fix(row) }
        return try JSONSerialization.data(withJSONObject: body)
    }
}

extension MacThreadRegression {
    static func instanceConnectionCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".test") == true, let fixture = model.fixture,
              let root = ProcessInfo.processInfo.environment["INSTANCE_SWIFT_FIXTURE_ROOT"],
              let catalog = model.catalogStore, let owner = model.identity.npub else { throw Failure(description: "Owned Test fixture required") }
        print("INSTANCE_OWNED_APP_FIXTURE " + fixture.directory.path); fflush(stdout)
        let ready = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent("ready.json"))) as! [String: Any]
        let port = ready["port"] as! Int, origin = ready["signing_origin"] as! String
        var binding = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/__fresh_core_fixture/owner")!)
        binding.httpMethod = "POST"; binding.httpBody = try JSONSerialization.data(withJSONObject: ["owner_npub": owner])
        binding.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (_, bound) = try await URLSessionTransport().send(binding)
        try require(bound.statusCode == 200, "synthetic fixture owner bound")
        let (data, response) = try await URLSessionTransport().send(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v4/installation/connection-envelope")!))
        guard response.statusCode == 200, let body = try JSONSerialization.jsonObject(with: data) as? [String: Any], let code = body["envelope"] as? String else { throw Failure(description: "Actual producer envelope unavailable") }
        let locator = try await Task.detached { try InstanceConnection.parse(code) }.value
        let mode = ready["selected"] as? String ?? locator.policy.preferred
        try require(try locator.origin(mode: mode).description == origin, "selected preferred route matches fixture")
        let listingDeadline = ContinuousClock.now + .seconds(25)
        while model.workspaceEntries.isEmpty, ContinuousClock.now < listingDeadline { try await Task.sleep(for: .milliseconds(100)) }
        guard let legacy = model.workspaceEntries.first else { throw Failure(description: "legacy entry unavailable") }
        model.setWorkspaceEnabled(legacy, true)
        let deadline = ContinuousClock.now + .seconds(25)
        while legacy.runtime?.validated != true, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(100)) }
        guard let legacyRuntime = legacy.runtime, legacyRuntime.validated else { throw Failure(description: "legacy runtime unavailable") }
        let target = ChatTarget(connectionId: legacy.connection.id, workspaceId: legacy.workspace.id, channelId: FixtureTower.generalChannel)
        // Seed an existing failed request while the sender is quiescent; an active sender may
        // legitimately acknowledge a newly enqueued row before this fixture freezes it.
        model.setWorkspaceEnabled(legacy, false)
        await legacyRuntime.pause()
        await legacyRuntime.engine.waitUntilIdle()
        let frozenItem = try await legacyRuntime.store.writer.enqueueSend(target: target, origin: legacy.connection.origin,
            signerNpub: owner, appNpub: legacy.workspace.appNpub, body: "Instance import preserves a frozen request", mentions: [])
        let frozenBytes = try await OutboxRequest.build(frozenItem, signer: legacyRuntime.sync.identity)
        _ = try await legacyRuntime.store.writer.freezeOutbox(id: frozenItem.id, request: frozenBytes)
        try await legacyRuntime.store.writer.markOutbox(id: frozenItem.id, state: .failed, error: "Synthetic retained request; explicit retry required")
        model.setWorkspaceEnabled(legacy, true)
        let resumeDeadline = ContinuousClock.now + .seconds(25)
        while !(legacyRuntime.validated && legacyRuntime.writeActivity.isEnabled), ContinuousClock.now < resumeDeadline { try await Task.sleep(for: .milliseconds(100)) }
        try require(legacyRuntime.validated && legacyRuntime.writeActivity.isEnabled, "legacy sender resumed after fixture seeding")
        try await legacyRuntime.store.writer.saveDraft(target, Draft(text: "Instance import preserves local draft", mentions: []))
        let connectionsBefore = try await catalog.reader.connections()
        let queueBefore = try await legacyRuntime.store.reader.outbox(connectionId: legacy.connection.id, signerNpub: owner)
        try require(queueBefore.contains { $0.id == frozenItem.id && $0.request == frozenBytes && $0.state == .failed }, "signed frozen existing request seeded before instance flow")
        let countBeforePin = MacInstanceFixture.requests.load().count
        let conflicting = try await catalog.writer.saveConnection(ConnectionRecord(origin: TowerOrigin(origin), signerNpub: owner, towerNpub: owner))
        do { _ = try await model.instanceCoreConnection(code, mode: mode); throw Failure(description: "saved identity mismatch accepted") }
        catch is Failure { throw Failure(description: "saved identity mismatch accepted") } catch {}
        try require(MacInstanceFixture.requests.load().count == countBeforePin, "saved service mismatch rejects before transport")
        try await catalog.writer.removeConnection(id: conflicting.id)
        MacInstanceFixture.deny.save(true)
        let before = MacInstanceFixture.requests.load().count
        do { _ = try await model.instanceCoreConnection(code, mode: mode); throw Failure(description: "denial accepted") }
        catch is Failure { throw Failure(description: "denial accepted") } catch {}
        let denial = Array(MacInstanceFixture.requests.load().dropFirst(before))
        try require(denial.count == 1 && denial[0].url?.path == "/api/v4/installation/identity-proof", "denial stops before workspace requests, no fallback")
        MacInstanceFixture.deny.save(false)
        MacInstanceFixture.proofDelay.save(true)
        let countBeforeCancel = MacInstanceFixture.requests.load().count
        let cancelled = Task { try await model.instanceCoreConnection(code, mode: mode) }
        let proofDeadline = ContinuousClock.now + .seconds(5)
        while MacInstanceFixture.requests.load().count == countBeforeCancel, ContinuousClock.now < proofDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try require(MacInstanceFixture.requests.load().count > countBeforeCancel, "proof actually suspended before cancellation")
        let readStart = ContinuousClock.now
        let cachedDraft = try await legacyRuntime.store.reader.draft(target)
        let elapsed = (ContinuousClock.now - readStart).components
        let cachedReadMs = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        try require(cachedDraft?.text == "Instance import preserves local draft", "local draft remains readable during proof")
        model.cancelFreshCoreConnection()
        do { _ = try await cancelled.value; throw Failure(description: "cancelled proof accepted") }
        catch is Failure { throw Failure(description: "cancelled proof accepted") } catch {}
        MacInstanceFixture.proofDelay.save(false)
        try require(try await catalog.reader.connections() == connectionsBefore, "denial and cancellation persist no backend")
        let stale = try await model.instanceCoreConnection(code, mode: mode)
        model.cancelFreshCoreConnection()
        do { _ = try await stale.workspaces(); throw Failure(description: "cancelled chooser read accepted") }
        catch is Failure { throw Failure(description: "cancelled chooser read accepted") } catch {}
        let flow = try await model.instanceCoreConnection(code, mode: mode)
        try require(try await flow.workspaces().isEmpty, "real core backend starts empty")
        let workspace = try await flow.create(name: "Mac instance-code workspace")
        _ = try await flow.select(workspace.id)
        _ = try await flow.review(); try await flow.cancelReview()
        try require(try await flow.restoreReview() == nil, "review cancellation does not approve")
        try require(try await catalog.reader.connections() == connectionsBefore, "workspace review does not attach")
        let review = try await flow.review()
        try require(try await flow.restoreReview()?.review == review, "exact review is durable")
        try await flow.approve(reviewedApprovalSha256: review.approvalSha256)
        try await model.attachApprovedFreshWorkspace(flow: flow, workspace: workspace)
        let attachmentDeadline = ContinuousClock.now + .seconds(10)
        while !model.workspaceEntries.contains(where: { $0.workspace.id == workspace.id }), ContinuousClock.now < attachmentDeadline { try await Task.sleep(for: .milliseconds(100)) }
        guard let entry = model.workspaceEntries.first(where: { $0.workspace.id == workspace.id }) else { throw Failure(description: "approved native attachment missing") }
        model.setWorkspaceEnabled(entry, true)
        let runtimeDeadline = ContinuousClock.now + .seconds(30)
        while entry.runtime?.validated != true, ContinuousClock.now < runtimeDeadline { try await Task.sleep(for: .milliseconds(100)) }
        try require(entry.runtime?.coreRuntime != nil && entry.runtime?.writeActivity.isEnabled == true, "default enabled native core runtime validates")
        try require(legacy.runtime === legacyRuntime, "legacy runtime identity retained")
        try require(try await legacyRuntime.store.reader.draft(target)?.text == "Instance import preserves local draft", "legacy draft retained")
        let queueAfter = try await legacyRuntime.store.reader.outbox(connectionId: legacy.connection.id, signerNpub: owner)
        try require(queueBefore == queueAfter, "existing queue retained")
        let requests = MacInstanceFixture.requests.load()
        let proofs = requests.filter { $0.url?.path == "/api/v4/installation/identity-proof" }
        let nonces = proofs.compactMap { URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value }
        try require(Set(nonces).count == nonces.count && proofs.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil }, "each attempt uses fresh public nonce")
        try require(!requests.contains { $0.url!.path.contains("flightdeck-pg") || $0.url!.path == "/.well-known/nstack.json" }, "new code makes no legacy probe")
        let report: [String: Any] = ["passed": true, "mode": ready["mode"]!, "selected_mode": mode, "production_default_bundle": true,
            "public_fresh_proof": true, "saved_service_mismatch_rejected_before_network": true, "cancel_suspended_proof": true, "cancel_chooser": true, "deny_no_fallback": true,
            "create_select_review_cancel_exact_approval_attach": true, "native_core_runtime": true, "legacy_runtime_draft_queue_preserved": true,
            "requests": requests.count, "proof_attempts": proofs.count, "retained_frozen_queue_rows": queueBefore.count, "cached_read_during_proof_ms": cachedReadMs, "source_only": true, "MacBook_installed": false]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: root).appendingPathComponent("native-result.json"))
        print("PASS: instance paste through production AppModel, proof, cancellation, exact approval and core runtime; legacy local state preserved")
        _ = window
    }
}
#endif
