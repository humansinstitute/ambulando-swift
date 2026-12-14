import XCTest
@testable import AmbulandoLocalAgent

/// Fixtures mirror ambulando-web `docs/contracts/ai-service-v1.md` §3/§6 and `services/ai/src` `account` and `grant_json`
/// (read at ambulando-web d36edba). They are contract fixtures, not a live relay response.
final class ManagedRelayModelsTests: XCTestCase {
    func testSelectedModelsArePerAgentAndSurviveReopeningAndModeChanges() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("agent.sqlite").path
        let db = try LocalAgentDatabase(path: path)
        let other = try LocalAgentDatabase(path: ":memory:")
        var config = try db.providerConfig()
        XCTAssertEqual(config.managedCallLimit, 12)
        for value in [1, 4, 12, 64, 65, 9007199254740991, 5000] {
            XCTAssertEqual(ProviderConfiguration.parseManagedCalls(String(value)), value)
            config.managedCallLimit = value
            XCTAssertEqual(config.managedCallLimit, value)
        }
        for invalid in ["", "-1", "0", "1.2", "+2", "1e3", "9007199254740992", "99999999999999999999"] {
            XCTAssertNil(ProviderConfiguration.parseManagedCalls(invalid))
        }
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

    func testUnlimitedAndPrepaidGrantDecisions() throws {
        let accountID = UUID().uuidString.lowercased()
        let id = UUID().uuidString.lowercased()
        var account = ManagedRelayAccount(accountId: accountID, availableDisplay: "", unlimited: true,
                                          availablePicoUSD: "0", admissionState: "ok", topupOptionsUSDCents: [])
        var provider = ProviderConfiguration.managedDefault
        var record = ["grant_id": id, "account_id": accountID, "agent_npub": "agent", "payer_npub": "payer",
                      "workspace_id": "here", "state": "active", "expires_at": "2026-01-01T00:00:00Z"]
        func resolve(_ count: Int = 1) throws -> String? {
            let data = try JSONSerialization.data(withJSONObject: ["version": 1, "grants": Array(repeating: record, count: count)])
            return try RelayGrantRecord.resolve(data, account: account, payer: "payer", agent: "agent",
                                                workspace: "here", config: provider)
        }
        XCTAssertNil(try resolve(0))
        XCTAssertEqual(try resolve(), id)
        XCTAssertThrowsError(try resolve(200))
        provider.tinfoilGrantId = id
        XCTAssertThrowsError(try resolve(0))
        record["state"] = "expired"
        XCTAssertNil(try resolve())
        record["state"] = "revoked"
        XCTAssertThrowsError(try resolve())
        record["state"] = "expired"
        record["revoked_at"] = "2026-01-02"
        XCTAssertThrowsError(try resolve())
        record["revoked_at"] = nil
        for field in ["workspace_id", "payer_npub", "account_id", "agent_npub"] {
            let value = record[field]
            record[field] = "another"
            XCTAssertThrowsError(try resolve())
            record[field] = value
        }
        account.unlimited = false
        XCTAssertThrowsError(try resolve())
        record["state"] = "active"
        provider.automaticGrant = true
        XCTAssertThrowsError(try resolve())
        provider.automaticGrant = false
        XCTAssertEqual(try resolve(), id)
        record["state"] = "expired"
        XCTAssertThrowsError(try resolve())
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
        try await scoped.answer(request, provider: nil, failure: "Access revoked")
        let finished = try await job
        XCTAssertEqual(finished.errorCode, "managed_access")
        XCTAssertEqual(finished.result, "Access revoked")
        do {
            try await scoped.answer(request, provider: nil, failure: "replay")
            XCTFail("Accepted a stale answer")
        } catch {}
    }
}
