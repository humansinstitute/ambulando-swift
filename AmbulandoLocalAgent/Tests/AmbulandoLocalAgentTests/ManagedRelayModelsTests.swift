import XCTest
@testable import AmbulandoLocalAgent

/// Fixtures mirror ambulando-web `docs/contracts/ai-service-v1.md` §3/§6 and `services/ai/src` `account` and `grant_json`
/// (read at ambulando-web d36edba). They are contract fixtures, not a live relay response.
final class ManagedRelayModelsTests: XCTestCase {
    func testRetryFrameRequiresCommittedRejection() throws {
        let db = try LocalAgentDatabase(path: ":memory:")
        func frame(_ call: String) throws -> [String: Any] {
            try ManagedResponseJournal.failureFrame(id: 12, call: call, status: 429,
                                                     code: "rate_limited", message: "Rate limited", db: db)
        }
        XCTAssertThrowsError(try frame("missing"))
        let call = try db.recordSideEffectIntent(jobId: "job", bindingId: "binding", operationKey: "post", digest: "digest")
        XCTAssertEqual(try frame(call)["status"] as? Int, 429)
        XCTAssertEqual(try db.listSideEffects(status: "rejected").map(\.id), [call])
    }

    func testRateLimitJournalRequiresMatchingAuthenticatedResponse() throws {
        XCTAssertEqual(ManagedResponseJournal.rejectionStatus(429), "rejected")
        XCTAssertEqual(ManagedResponseJournal.rejectionStatus(503), "uncertain")
        let db = try LocalAgentDatabase(path: ":memory:")
        var journal = ManagedResponseJournal()
        for (id, status) in [429, 200, 429, 503].enumerated() {
            let call = try db.recordSideEffectIntent(id: String(id), jobId: "job", bindingId: "binding",
                                                     operationKey: "post", digest: "digest")
            try journal.received(id: id, call: call, status: status, encrypted: true, db: db)
        }
        XCTAssertFalse(try journal.confirm(id: 0, rejected: false, db: db))
        XCTAssertFalse(try journal.confirm(id: 1, rejected: true, db: db))
        XCTAssertFalse(try journal.confirm(id: 3, rejected: true, db: db))
        XCTAssertEqual(try db.listSideEffects(status: "uncertain").count, 4)
        XCTAssertTrue(try journal.confirm(id: 0, rejected: true, db: db))
        XCTAssertTrue(try journal.confirm(id: 1, rejected: false, db: db))
        XCTAssertFalse(try journal.confirm(id: 0, rejected: true, db: db))
        XCTAssertEqual(try db.listSideEffects(status: "rejected").map(\.id), ["0"])
        XCTAssertEqual(try db.listSideEffects(status: "completed").map(\.id), ["1"])
        XCTAssertEqual(try db.listSideEffects(status: "uncertain").count, 2)
    }

    func testSelectedModelsArePerAgentAndSurviveReopeningAndModeChanges() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("agent.sqlite").path
        let db = try LocalAgentDatabase(path: path)
        let other = try LocalAgentDatabase(path: ":memory:")
        var config = try db.providerConfig()
        XCTAssertEqual(config.managedCallLimit, 256)
        try db.setProviderConfig(config)
        XCTAssertEqual(try LocalAgentDatabase(path: path).providerConfig().managedCallLimit, 256)
        XCTAssertEqual(ProviderConfiguration.managedCallPresets, [64, 128, 256, 512, 1024])
        for value in ProviderConfiguration.managedCallPresets + [1, 4, 12, 65, 9007199254740991, 5000] {
            XCTAssertEqual(ProviderConfiguration.parseManagedCalls(String(value)), value)
            config.managedCallLimit = value
            try db.setProviderConfig(config)
            XCTAssertEqual(try LocalAgentDatabase(path: path).providerConfig().managedCallLimit, value)
        }
        for invalid in ["", " 1", "abc", "-1", "0", "1.2", "+2", "1e3", "9007199254740992", "99999999999999999999"] {
            XCTAssertNil(ProviderConfiguration.parseManagedCalls(invalid))
        }
        config.spendingTerm = .threeWeeks
        config.automaticGrant = false
        config.spendingUntil = Date(timeIntervalSince1970: 2000000000)
        config.modelId = "selected-model"
        config.tinfoilGrantId = "original"
        config.tinfoilPayerAccountId = "payer"
        try db.setProviderConfig(config)
        XCTAssertEqual(try other.providerConfig(), .managedDefault)
        let reopened = try LocalAgentDatabase(path: path)
        let selected = try reopened.providerConfig()
        XCTAssertEqual(selected.modelId, "selected-model")
        var open = selected.switching(to: .byoOpenRouter)
        XCTAssertEqual(open.modelId, ProviderConfiguration().modelId)
        open.modelId = "byo/other"
        try reopened.setProviderConfig(open.switching(to: .byoCLISDK))
        var restored = try db.providerConfig().switching(to: .managedTinfoil)
        XCTAssertEqual(restored.modelId, "selected-model")
        XCTAssertEqual(restored.tinfoilGrantId, "original")
        XCTAssertEqual(restored.spendingTerm, .threeWeeks)
        XCTAssertEqual(restored.spendingUntil, config.spendingUntil)
        XCTAssertEqual(restored.managedCallLimit, 5000)
        restored = restored.switching(to: .managedTinfoil)
        restored.tinfoilGrantId = "renewed"
        XCTAssertEqual(restored.modelId, "selected-model")
        XCTAssertEqual(restored.tinfoilPayerAccountId, "payer")
        XCTAssertEqual(restored.switching(to: .byoOpenRouter).modelId, "byo/other")
    }

    func testAccountProjectionParsesContractShape() throws {
        let json = """
        {"version":1,"account_id":"6f2f0a52-3f6d-4c0e-9d57-0d1d1c6f2a11","owner":{"kind":"person","npub":"npub1x"},"currency":"USD",
         "available":{"pico_usd":"210000000000","display":"USD 0.21"},"monthly_included":{"pico_usd":"0","display":"USD 0.00","expires_at":null},
         "purchased":{"pico_usd":"0","display":"USD 0.00"},"held":{"pico_usd":"0","display":"USD 0.00","open_calls":0},"pending_reconcile":{"count":0},
         "debt":{"pico_usd":"0","display":"USD 0.00"},"admission":{"state":"ok","minimum":{"pico_usd":"210000000000","display":"USD 0.21"}},
         "topup_options_usd_cents":[2500,5000],"as_of":"2026-12-11T00:00:00Z"}
        """
        let account = try ManagedRelayAccount.parse(Data(json.utf8))
        XCTAssertFalse(account.unlimited)
        let admin = json.replacingOccurrences(of: #""version":1"#, with: #""version":1,"unlimited":true"#)
        XCTAssertTrue(try ManagedRelayAccount.parse(Data(admin.utf8)).unlimited)
        XCTAssertEqual(account.availableDisplay, "USD 0.21")
        XCTAssertEqual(account.admissionState, "ok")
        XCTAssertEqual(account.minimumDisplay, "USD 0.21")
        XCTAssertEqual(account.topupOptionsUSDCents, [2500, 5000])
    }

    func testEmptyAccountReportsInsufficientCreditInsteadOfHealthy() throws {
        let json = """
        {"version":1,"account_id":"6f2f0a52-3f6d-4c0e-9d57-0d1d1c6f2a11","available":{"pico_usd":"0","display":"USD 0.00"},
         "admission":{"state":"insufficient_credit","minimum":{"pico_usd":"210000000000","display":"USD 0.21"}}}
        """
        let account = try ManagedRelayAccount.parse(Data(json.utf8))
        XCTAssertEqual(account.admissionState, "insufficient_credit")
        XCTAssertEqual(account.availablePicoUSD, "0")
    }

    func testUnexpectedAccountShapeFailsLoudly() {
        XCTAssertThrowsError(try ManagedRelayAccount.parse(Data("{\"ok\":true}".utf8)))
    }

    func testGrantResponseAndRequestBody() throws {
        let response = """
        {"grant_id":"b9d1c8b4-3d0f-4f0a-8a42-0f5c0d9a1e22","account_id":"6f2f0a52-3f6d-4c0e-9d57-0d1d1c6f2a11","payer_npub":"npub1payer",
         "agent_npub":"npub1agent","workspace_id":"ws","expires_at":"2026-12-18T00:00:00Z","created_at":"2026-12-11T00:00:00Z","revoked_at":null,"state":"active"}
        """
        let grant = try ManagedRelayGrant.parse(Data(response.utf8))
        XCTAssertEqual(grant.state, "active")
        XCTAssertEqual(grant.agentNpub, "npub1agent")

        let body = try ManagedRelayGrant.requestBody(grantId: "b9d1c8b4-3d0f-4f0a-8a42-0f5c0d9a1e22", agentNpub: "npub1agent", workspaceId: "ws",
                                                     expiresAt: Date(timeIntervalSince1970: 1_800_000_000))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(object["account_id"], "the relay resolves the payer's own personal account")
        XCTAssertEqual(object["expires_at"] as? String, "2027-01-15T08:00:00Z")
        XCTAssertEqual(Set(object.keys), ["grant_id", "agent_npub", "workspace_id", "expires_at"])
    }
}

extension ManagedRelayModelsTests {
    func testPersonalEntitlementRequiresMatchingOwner() throws {
        let data = Data(#"{"version":1,"account_id":"test","owner":{"kind":"person","npub":"payer"},"unlimited":true,"available":{"pico_usd":"0","display":"0"},"admission":{"state":"ok"}}"#.utf8)
        XCTAssertTrue(try ManagedRelayAccount.parse(data, payer: "payer").unlimited)
        XCTAssertThrowsError(try ManagedRelayAccount.parse(data, payer: "another"))
    }

    func testSocratesLegacyGrantAndApprovalBoundaries() throws {
        let accountID = UUID().uuidString.lowercased()
        let id = UUID().uuidString.lowercased()
        var account = ManagedRelayAccount(accountId: accountID, availableDisplay: "", unlimited: true,
                                          availablePicoUSD: "0", admissionState: "ok", topupOptionsUSDCents: [])
        var provider = ProviderConfiguration.managedDefault
        var record = ["grant_id": id, "account_id": accountID, "agent_npub": "agent", "payer_npub": "payer",
                      "workspace_id": "here", "state": "active", "expires_at": "2026-01-01T00:00:00Z"]
        let end = try XCTUnwrap(ISO8601DateFormatter().date(from: record["expires_at"]!))
        var now = end.addingTimeInterval(-1)
        func resolve(_ count: Int = 1) throws -> String? {
            let data = try JSONSerialization.data(withJSONObject: ["version": 1, "grants": Array(repeating: record, count: count)])
            return try RelayGrantRecord.resolve(data, account: account, payer: "payer", agent: "agent",
                                                workspace: "here", config: provider, now: now)?.grant_id
        }
        XCTAssertThrowsError(try resolve(0))
        XCTAssertThrowsError(try resolve())
        provider.tinfoilGrantId = id
        XCTAssertThrowsError(try resolve())
        provider.tinfoilPayerAccountId = accountID
        account.unlimited = false
        XCTAssertNil(provider.automaticGrant)
        XCTAssertEqual(try resolve(), id)
        XCTAssertThrowsError(try resolve(0))
        XCTAssertThrowsError(try resolve(2))
        XCTAssertThrowsError(try resolve(200))
        for field in ["workspace_id", "payer_npub", "account_id", "agent_npub", "expires_at"] {
            let value = record[field]
            record[field] = "another"
            XCTAssertThrowsError(try resolve())
            record[field] = value
        }
        provider.automaticGrant = true
        XCTAssertThrowsError(try resolve())
        provider.automaticGrant = nil
        now = end
        XCTAssertThrowsError(try resolve())
        now = end.addingTimeInterval(1)
        XCTAssertThrowsError(try resolve())
        provider.spendingTerm = .forever
        XCTAssertThrowsError(try resolve())
        provider.automaticGrant = false
        XCTAssertNil(try resolve())
        record["revoked_at"] = "2026-01-02"
        XCTAssertThrowsError(try resolve())
        record["revoked_at"] = nil
        record["state"] = "revoked"
        XCTAssertThrowsError(try resolve())
        record["state"] = "active"
        provider.spendingRevoked = true
        XCTAssertThrowsError(try resolve())
        provider.spendingRevoked = false
        provider.spendingTerm = .threeWeeks
        provider.spendingUntil = now
        XCTAssertThrowsError(try resolve())
        now = end.addingTimeInterval(-1)
        account.admissionState = "insufficient_credit"
        XCTAssertThrowsError(try resolve()) { XCTAssertTrue($0.localizedDescription.contains("Insufficient credit")) }
    }

    func testTimedPermissionAndRevocation() throws {
        let start = Date(timeIntervalSince1970: 100)
        var config = ProviderConfiguration.managedDefault
        XCTAssertFalse(config.permitsSpending(at: start))
        config.tinfoilGrantId = "verified"
        config.automaticGrant = false
        for (term, days) in [(SpendingTerm.day, 1), (.week, 7), (.threeWeeks, 21)] {
            config.spendingTerm = term
            config.spendingUntil = term.deadline(from: start)
            let end = start.addingTimeInterval(Double(days * 86400))
            XCTAssertTrue(config.permitsSpending(at: end.addingTimeInterval(-0.01)))
            XCTAssertFalse(config.permitsSpending(at: end))
            XCTAssertFalse(config.permitsSpending(at: end.addingTimeInterval(1)))
        }
        config.spendingTerm = .forever
        config.spendingUntil = nil
        XCTAssertTrue(config.permitsSpending(at: .distantFuture))
        config.spendingRevoked = true
        XCTAssertFalse(config.permitsSpending(at: start))
    }

    func testSocratesCursorMovementPreservesOnlySameAuthority() {
        let original = WorkspaceEnrollmentBinding(origin: "origin", workspaceId: "w", appNpub: "app", agentNpub: "a")
        var moved = original
        moved.cursor = "next"
        XCTAssertTrue(original.sameAuthority(as: moved))
        let changes: [(inout WorkspaceEnrollmentBinding) -> Void] = [
            { $0.enabled = false }, { $0.trustedAuthors = ["different"] }, { $0.authorNonce = "new" },
            { $0.workspaceId = "other" }, { $0.appNpub = "other" }, { $0.agentNpub = "other" },
            { $0.origin = "other" }, { $0.id = "other" }, { $0.consumerId = "other" },
            { $0.subscriptionId = "other" }, { $0.cursorGap = "gap" }
        ]
        for change in changes {
            var changed = moved
            change(&changed)
            XCTAssertFalse(original.sameAuthority(as: changed))
        }
    }

    func testManagedJobRequiresScopedAnswerAndRejectsReplay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = try LocalAgentRegistry(hostRoot: root.appendingPathComponent("host"),
                                              baseParent: root.appendingPathComponent("agents"),
                                              secretStore: InMemorySecretStore(), deviceName: "Test")
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let url = root.appendingPathComponent("endpoint.json")
        let server = try HostControlServer(registry: registry, descriptorURL: url)
        _ = try await server.start()
        defer { server.stop() }
        let client = LocalAgentHostClient(descriptor: try LocalAgentHostClient.loadDescriptor(from: url))
        let row = try await client.createAgent(name: "Kimi", baseFolder: nil)
        let scoped = client.scoped(to: row.id)
        let host = try await registry.engine(id: row.id)
        let owner = try XCTUnwrap(NostrKeys.npub(publicKeyHex: String(repeating: "12", count: 32)))
        var binding = WorkspaceEnrollmentBinding(origin: "https://example.invalid", workspaceId: "w",
            appNpub: "app", agentNpub: row.agentNpub, subscriptionId: "sub", trustedAuthors: [owner])
        try host.db.saveBinding(binding)
        let snapshot = try await scoped.state()
        XCTAssertNotNil(snapshot.bindings.first?.authorNonce)
        XCTAssertNil(try host.db.listBindings().first?.authorNonce)
        binding.cursor = "advanced"
        try host.db.saveBinding(binding)
        var timed = snapshot.provider
        timed.spendingUntil = Date(timeIntervalSince1970: 2000000000)
        timed.spendingTerm = .week
        timed.spendingGeneration = UUID()
        timed.spendingRevision = 3
        try await scoped.replaceProvider(timed, expected: snapshot.provider, bindings: snapshot.bindings)
        let saved = try await scoped.state()
        XCTAssertEqual(saved.provider, timed)
        do {
            try await scoped.replaceProvider(snapshot.provider, expected: snapshot.provider, bindings: snapshot.bindings)
            XCTFail("Accepted stale provider write")
        } catch {}
        var stale = saved.bindings
        stale[0].authorNonce = UUID().uuidString
        for expected in [stale, saved.bindings] {
            if expected == saved.bindings {
                binding.subscriptionId = "changed"
                try host.db.saveBinding(binding)
            }
            do {
                try await scoped.replaceProvider(snapshot.provider, expected: timed, bindings: expected)
                XCTFail("Accepted stale binding")
            } catch {}
            XCTAssertEqual(try host.db.providerConfig(), timed)
        }
        async let job = scoped.runLocalTask(prompt: "test", folderPath: root.path)
        var pending: ManagedChallenge?
        for _ in 0..<50 {
            pending = try await scoped.challenge()
            if pending != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let request = try XCTUnwrap(pending)
        XCTAssertEqual(request.agent, row.agentNpub)
        let other = try await client.challenge()
        XCTAssertNil(other)
        try await scoped.answer(request, provider: timed, failure: "Access revoked")
        let finished = try await job
        XCTAssertEqual(finished.errorCode, "managed_access")
        XCTAssertEqual(finished.result, "Access revoked")
        do {
            try await scoped.answer(request, provider: nil, failure: "replay")
            XCTFail("Accepted a stale answer")
        } catch {}
    }
}

extension ManagedRelayModelsTests {
    func testHostChecksLiveBindingDuringSocratesAuthorization() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try LocalAgentHostEngine(privateRoot: root, secretStore: InMemorySecretStore())
        var binding = WorkspaceEnrollmentBinding(origin: "https://example.invalid", workspaceId: "w",
                                                 appNpub: "app", agentNpub: "agent", trustedAuthors: [try XCTUnwrap(NostrKeys.npub(publicKeyHex: String(repeating: "12", count: 32)))])
        let job = LocalAgentJob(id: "test", bindingId: binding.id, kind: "chat", prompt: "", status: "queued",
                                result: "", transcript: "", createdAt: 0, updatedAt: 0)
        var provider = ProviderConfiguration.managedDefault
        provider.tinfoilGrantId = UUID().uuidString.lowercased()
        provider.tinfoilPayerAccountId = UUID().uuidString.lowercased()
        provider.spendingUntil = Date().addingTimeInterval(1800)
        try await host.setProviderConfig(provider)
        for changeOwner in [false, true] {
            try host.db.saveBinding(binding)
            let initial = try host.db.providerConfig()
            async let result = host.authorize(job, initial)
            for _ in 0..<100 {
                if await host.managedChallenge != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let pending = await host.managedChallenge
            let challenge = try XCTUnwrap(pending)
            binding.cursor = UUID().uuidString
            if changeOwner { binding.trustedAuthors = ["other"] }
            try host.db.saveBinding(binding)
            XCTAssertNotNil(challenge.binding?.authorNonce)
            var renewal = initial
            renewal.tinfoilGrantId = UUID().uuidString.lowercased()
            do {
                try await host.answerManaged(.init(nonce: challenge.nonce, provider: renewal, failure: nil))
                XCTAssertFalse(changeOwner)
            } catch { XCTAssertTrue(changeOwner) }
            XCTAssertEqual(try host.db.providerConfig(), changeOwner ? initial : renewal)
            do {
                let approved = try await result
                XCTAssertFalse(changeOwner)
                XCTAssertEqual(approved, renewal)
            } catch {
                XCTAssertTrue(changeOwner)
                XCTAssertTrue(error.localizedDescription.contains("settings changed"))
            }
        }
        await host.shutdown()
    }
}

extension ManagedRelayModelsTests {
    @MainActor
    func testReplacementCommitAndCompensationOrdering() async throws {
        enum Fault: Error, CaseIterable { case write, lostReply, unreadable, rollback, retire, none }
        var old = ProviderConfiguration.managedDefault
        old.tinfoilGrantId = UUID().uuidString
        old.tinfoilPayerAccountId = UUID().uuidString
        old.managedBoundary = "scope"
        var next = old
        next.tinfoilGrantId = UUID().uuidString
        for fault in Fault.allCases {
            var durable = old
            var actions = [String]()
            do {
                try await ManagedGrantReplacement.commit(previous: old, candidate: next, save: {
                    actions.append("save")
                    if [.write, .unreadable, .rollback].contains(fault) { throw Fault.write }
                    durable = next
                    if fault == .lostReply { throw fault }
                }, read: {
                    actions.append("read")
                    if fault == .unreadable { throw fault }
                    return durable
                }, rollback: {
                    actions.append("withdraw new")
                    if fault == .rollback { throw fault }
                }, retire: {
                    actions.append("withdraw old")
                    if fault == .retire { throw fault }
                })
                XCTAssertTrue(fault == .none || fault == .lostReply)
            } catch let failure as Fault { XCTAssertEqual(failure, fault) }
            switch fault {
            case .write, .rollback: XCTAssertEqual(actions, ["save", "read", "withdraw new"])
            case .unreadable: XCTAssertEqual(actions, ["save", "read"])
            case .lostReply: XCTAssertEqual(actions, ["save", "read", "withdraw old"])
            case .none, .retire: XCTAssertEqual(actions, ["save", "withdraw old"])
            }
            XCTAssertEqual(durable, actions.contains("withdraw old") ? next : old)
        }
    }

    func testOverlappingGrantsAndNewerRevocations() throws {
        let account = ManagedRelayAccount(accountId: UUID().uuidString, availableDisplay: "", unlimited: true,
            availablePicoUSD: "0", admissionState: "ok", topupOptionsUSDCents: [])
        let old = UUID().uuidString, new = UUID().uuidString
        var config = ProviderConfiguration.managedDefault
        config.tinfoilPayerAccountId = account.accountId
        func row(_ id: String, _ state: String) -> [String: String] {
            ["grant_id": id, "account_id": account.accountId, "agent_npub": "agent", "payer_npub": "payer",
             "workspace_id": "w", "state": state, "expires_at": "2030-01-01T00:00:00Z"]
        }
        func resolve(_ id: String, _ newer: String, _ older: String, cleanup: Set<String> = []) throws -> String? {
            config.tinfoilGrantId = id
            let data = try JSONSerialization.data(withJSONObject: ["version": 1, "grants": [row(new, newer), row(old, older)]])
            return try RelayGrantRecord.resolve(data, account: account, payer: "payer", agent: "agent",
                workspace: "w", config: config, rolledBack: cleanup, now: Date(timeIntervalSince1970: 1800000000))?.grant_id
        }
        XCTAssertEqual(try resolve(new, "active", "active"), new)
        XCTAssertEqual(try resolve(old, "active", "active"), old)
        XCTAssertEqual(try resolve(new, "active", "revoked"), new)
        XCTAssertThrowsError(try resolve(old, "revoked", "active"))
        XCTAssertThrowsError(try resolve(old, "revoked", "active", cleanup: [UUID().uuidString]))
        XCTAssertEqual(try resolve(old, "revoked", "active", cleanup: [new]), old)
        XCTAssertThrowsError(try resolve(old, "revoked", "revoked", cleanup: [new, old]))
    }
}

extension ManagedRelayModelsTests {
    func testForeverRequiresFreshHostSnapshotAfterReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemorySecretStore()
        let host = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        let owner = try XCTUnwrap(NostrKeys.npub(publicKeyHex: String(repeating: "12", count: 32)))
        let binding = WorkspaceEnrollmentBinding(origin: "https://example.invalid", workspaceId: "w",
            appNpub: "app", agentNpub: host.identity.npub, subscriptionId: "sub", trustedAuthors: [owner])
        try host.db.saveBinding(binding)
        var old = ProviderConfiguration.managedDefault
        old.spendingTerm = .week
        old.spendingUntil = Date(timeIntervalSince1970: 2000000000)
        old.automaticGrant = false
        old.tinfoilGrantId = UUID().uuidString
        old.tinfoilPayerAccountId = UUID().uuidString
        try await host.setProviderConfig(old)
        let prior = try await host.stateSnapshot()
        let raw = try XCTUnwrap(host.db.listBindings().first)
        // The original compare-and-swap rejected this unchanged enrollment.
        XCTAssertFalse(raw.sameAuthority(as: try XCTUnwrap(prior.bindings.first)))
        await host.shutdown()

        let reopened = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        let fresh = try await reopened.stateSnapshot()
        XCTAssertNotEqual(fresh.bindings.first?.authorNonce, prior.bindings.first?.authorNonce)
        var forever = old
        forever.spendingTerm = .forever
        forever.spendingUntil = nil
        forever.tinfoilGrantId = UUID().uuidString
        forever.spendingGeneration = UUID()
        do {
            try await reopened.replaceProvider(.init(expected: old, next: forever, bindings: prior.bindings))
            XCTFail("Accepted a nonce from an earlier host")
        } catch { XCTAssertTrue(error.localizedDescription.contains("authority changed")) }
        XCTAssertEqual(try reopened.db.providerConfig(), old)
        try await reopened.replaceProvider(.init(expected: old, next: forever, bindings: fresh.bindings))
        await reopened.shutdown()
        let restored = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        XCTAssertEqual(try restored.db.providerConfig(), forever)
        await restored.shutdown()
    }
}
