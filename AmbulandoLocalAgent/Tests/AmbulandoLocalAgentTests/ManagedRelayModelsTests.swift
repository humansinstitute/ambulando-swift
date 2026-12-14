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
        config.managedCallLimit = 500
        XCTAssertEqual(config.managedCallLimit, 64)
        config.managedCallLimit = 4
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
        XCTAssertEqual(restored.managedCallLimit, 4)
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
