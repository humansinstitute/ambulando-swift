import AmbulandoSyncCrypto
import Darwin
import Foundation
import Network
import P256K
import SQLite3
import Testing
import RoutineStorage
@testable import AmbulandoLocalAgent

/// Comprehensive regression suite for Phase 2 headless host:
/// - Cryptographic `device-primary` identity & fail-closed persistence
/// - Multi-app SQLite `bindings` migration & `(origin, workspace_id, agent_npub)` uniqueness
/// - Multi-app `HostLaunchBridge` `/api/v5/workspaces/{ws}/...` allowlisting & isolation
/// - Headless `AgentControlPlaneClient` + `AgentControlPlaneReconciler` Strengthened A approval gates,
///   repeated rotation, server state stripping, tag tampering, stale approval, legitimate approval,
///   active continuity, rollback protection, and IPC pairing.
@Suite(.serialized)
struct AgentControlHostTests {
    static let origin = "https://nstack.example.test"
    static let workspaceA = "2e5caefd-dd65-45d2-b747-ee874e8e5fc9"
    static let workspaceB = "11111111-2222-4333-8444-555555555555"
    static let appAmbulando = NostrKeys.npub(publicKeyHex: String(repeating: "aa", count: 32))!
    static let appAlexandria = NostrKeys.npub(publicKeyHex: String(repeating: "bb", count: 32))!
    static let appOther = NostrKeys.npub(publicKeyHex: String(repeating: "cc", count: 32))!

    private static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func keyPair(_ fill: UInt8) throws -> (secret: Data, npub: String) {
        let secret = Data(repeating: fill, count: 32)
        let priv = try P256K.Schnorr.PrivateKey(dataRepresentation: secret)
        let pub = Data(priv.xonly.bytes).hexString
        return (secret, try #require(AgentControlBech32.npub(publicKeyHex: pub)))
    }

    // MARK: - 1. Cryptographic Device Identity (`device-primary`)

    @Test func deviceIdentityPersistsAndFailsClosedWhenKeyMissing() async throws {
        let root = try Self.makeTempDir("ac-dev")
        let base = try Self.makeTempDir("ac-base")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: base)
        }
        let store = InMemorySecretStore()
        let reg1 = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        let devId1 = try await reg1.ensureDeviceIdentity()
        let info1 = await reg1.deviceIdentity()
        #expect(info1.deviceNpub == devId1.npub)
        #expect(NostrKeys.isValidNpub(devId1.npub))

        // Reloading registry recovers exact same device_npub.
        let reg2 = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        let devId2 = try await reg2.ensureDeviceIdentity()
        #expect(devId2.npub == devId1.npub)

        // Removing device-primary scalar while device.json pins deviceNpub MUST fail closed (never regenerate).
        try store.delete(service: KeychainLocalAgentSecretStore.identityService, account: LocalAgentIdentity.devicePrimaryAccount)
        let reg3 = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        await #expect(throws: (any Error).self) {
            _ = try await reg3.ensureDeviceIdentity()
        }
    }

    // MARK: - 2. Multi-App SQLite Bindings Migration & Uniqueness

    @Test func migratesLegacyBindingsToNullableAppNpubAndAllowedApps() throws {
        let root = try Self.makeTempDir("ac-sql")
        defer { try? FileManager.default.removeItem(at: root) }
        let dbPath = root.appendingPathComponent("local-agent.sqlite").path
        let agentNpub = try Self.keyPair(0x66).npub

        // Create a pre-migration legacy `bindings` table (`app_npub TEXT NOT NULL`, no `allowed_apps_json`,
        // two rows sharing `(origin, workspace_id, agent_npub)` with different `app_npub`s).
        var rawDB: OpaquePointer?
        try #require(sqlite3_open_v2(dbPath, &rawDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        let legacySQL = """
            CREATE TABLE bindings(
                id TEXT PRIMARY KEY,
                origin TEXT NOT NULL,
                workspace_id TEXT NOT NULL,
                app_npub TEXT NOT NULL,
                agent_npub TEXT NOT NULL,
                consumer_id TEXT NOT NULL,
                subscription_id TEXT NOT NULL DEFAULT '',
                trusted_authors TEXT NOT NULL DEFAULT '[]',
                cursor TEXT NOT NULL DEFAULT '',
                cursor_gap TEXT NOT NULL DEFAULT '',
                enabled INTEGER NOT NULL DEFAULT 1,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );
            INSERT INTO bindings VALUES('old-row','\(Self.origin)','\(Self.workspaceA)','\(Self.appAmbulando)','\(agentNpub)','c1','s1','[]','10','',1,100,100);
            INSERT INTO bindings VALUES('new-row','\(Self.origin)','\(Self.workspaceA)','\(Self.appAlexandria)','\(agentNpub)','c2','s2','[]','20','',1,200,200);
            """
        try #require(sqlite3_exec(rawDB, legacySQL, nil, nil, nil) == SQLITE_OK)
        // Simulate an interrupted rebuild. SQLite must roll back DROP on close.
        try #require(sqlite3_exec(rawDB, "BEGIN IMMEDIATE; CREATE TABLE bindings_v2 AS SELECT * FROM bindings; DROP TABLE bindings", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(rawDB)

        // Opening via LocalAgentDatabase migrates schema and deduplicates to the newest enabled row.
        let db = try LocalAgentDatabase(path: dbPath)
        let migrated = try db.listBindings()
        #expect(migrated.count == 1)
        #expect(migrated[0].id == "new-row")
        #expect(migrated[0].allowedApps == ["*"])
        #expect(migrated[0].cursor == "20")

        try #require(sqlite3_open(dbPath, &rawDB) == SQLITE_OK)
        try #require(sqlite3_exec(rawDB, "UPDATE bindings SET allowed_apps_json='bad'; ALTER TABLE bindings RENAME TO bindings_v2", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(rawDB)
        let recovered = try LocalAgentDatabase(path: dbPath)
        #expect(try recovered.listBindings().first?.allowedApps == [])
        #expect(try recovered.listBindings().first?.cursor == "20")

        // Saving a multi-app binding without `appNpub` and explicit `allowedApps` replaces by `(origin, workspace_id, agent_npub)`.
        let multiApp = WorkspaceEnrollmentBinding(
            id: "multi-app-row",
            origin: Self.origin,
            workspaceId: Self.workspaceA,
            appNpub: "",
            agentNpub: agentNpub,
            allowedApps: [Self.appAmbulando, Self.appAlexandria]
        )
        try db.saveBinding(multiApp)
        let afterSave = try db.listBindings()
        #expect(afterSave.count == 1)
        #expect(afterSave[0].id == "multi-app-row")
        #expect(afterSave[0].appNpub.isEmpty)
        #expect(afterSave[0].defaultAppNpub == nil)
        #expect(afterSave[0].allowedApps == [Self.appAmbulando, Self.appAlexandria])
    }

    // MARK: - 3. Multi-App HostLaunchBridge v5 Rules

    @Test func hostBridgeAllowsScopedV5MultiAppRoutesAndEnforcesAllowlist() throws {
        let dir = URL(fileURLWithPath: "/private/tmp/hb-v5-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let bridge = HostLaunchBridge()
        let store = InMemorySecretStore()
        let identity = try LocalAgentIdentity.loadOrCreate(secretStore: store, account: "agent-v5")
        try bridge.listen(directory: dir, store: store)
        defer {
            bridge.stop()
            try? FileManager.default.removeItem(at: dir)
        }

        func openLease(allowedApps: [String], jobKind: String = "chat", repairOnly: Bool? = nil) throws -> HostLaunchBridge.Lease {
            let ctx = HostBridgeContext(
                origin: Self.origin,
                workspace_id: Self.workspaceA,
                app_npub: nil,
                job_id: UUID().uuidString.lowercased(),
                job_kind: jobKind,
                repair_only: repairOnly
            )
            let policy = AgentSigningPolicy.jobBridge(
                origin: Self.origin,
                workspace: Self.workspaceA,
                allowedApps: allowedApps,
                repairOnly: repairOnly == true
            )
            let opened = bridge.open(
                context: ctx,
                agentId: "a1",
                agentNpub: identity.npub,
                sign: .init(identity: identity, policy: policy),
                authorized: { true }
            )
            let lease = try #require(opened)
            lease.attach(pid: getpid())
            return lease
        }

        func sign(_ lease: HostLaunchBridge.Lease, method: String, url: String, body: String? = nil) -> [String: Any] {
            var req: [String: Any] = [
                "v": 1,
                "session": lease.environment["AMBULANDO_HOST_SESSION"]!,
                "op": "sign_nip98",
                "method": method,
                "url": url,
                "created_at": Int64(Date().timeIntervalSince1970),
            ]
            if let body { req["body_sha256"] = SHA256Hex.of(body) }
            return bridge.respond(to: req, peerUID: geteuid(), peerPID: getpid())
        }

        // Allowlist: only Alexandria (not appOther).
        let scoped = try openLease(allowedApps: [Self.appAlexandria])
        defer { scoped.close() }

        let instRes = sign(scoped, method: "GET", url: "\(Self.origin)/api/v5/workspaces/\(Self.workspaceA)/installations")
        #expect(instRes["ok"] as? Bool == true)
        #expect(instRes["app_npub"] == nil)

        let capRes = sign(scoped, method: "GET", url: "\(Self.origin)/api/v5/workspaces/\(Self.workspaceA)/capabilities")
        #expect(capRes["ok"] as? Bool == true)

        let alexQuery = sign(scoped, method: "POST", url: "\(Self.origin)/api/v5/workspaces/\(Self.workspaceA)/apps/\(Self.appAlexandria)/tables/notes/query", body: "{}")
        #expect(alexQuery["ok"] as? Bool == true)

        // Non-allowlisted app denied!
        let otherDenied = sign(scoped, method: "POST", url: "\(Self.origin)/api/v5/workspaces/\(Self.workspaceA)/apps/\(Self.appOther)/tables/notes/query", body: "{}")
        #expect(otherDenied["ok"] as? Bool == false)
        #expect(otherDenied["code"] as? String == "operation_denied")

        // Other workspace denied!
        let otherWs = sign(scoped, method: "GET", url: "\(Self.origin)/api/v5/workspaces/\(Self.workspaceB)/installations")
        #expect(otherWs["code"] as? String == "workspace_denied")

        // Other origin denied!
        let otherOrigin = sign(scoped, method: "GET", url: "https://evil.example.test/api/v5/workspaces/\(Self.workspaceA)/installations")
        #expect(otherOrigin["code"] as? String == "origin_denied")

        // Wildcard ["*"] permits both Ambulando and Alexandria.
        let wildcard = try openLease(allowedApps: ["*"])
        defer { wildcard.close() }
        #expect(sign(wildcard, method: "POST", url: "\(Self.origin)/api/v5/workspaces/\(Self.workspaceA)/apps/\(Self.appAmbulando)/tables/foo/query", body: "{}")["ok"] as? Bool == true)
        #expect(sign(wildcard, method: "POST", url: "\(Self.origin)/api/v5/workspaces/\(Self.workspaceA)/apps/\(Self.appAlexandria)/tables/notes/query", body: "{}")["ok"] as? Bool == true)

        // repair_only and routine jobs keep v5 direct signing denied!
        let repairLease = try openLease(allowedApps: ["*"], jobKind: "routine", repairOnly: true)
        defer { repairLease.close() }
        #expect(sign(repairLease, method: "GET", url: "\(Self.origin)/api/v5/workspaces/\(Self.workspaceA)/installations")["code"] as? String == "operation_denied")

        let routineLease = try openLease(allowedApps: ["*"], jobKind: "routine", repairOnly: nil)
        defer { routineLease.close() }
        #expect(sign(routineLease, method: "POST", url: "\(Self.origin)/api/v5/workspaces/\(Self.workspaceA)/apps/\(Self.appAlexandria)/batch", body: "{}")["code"] as? String == "operation_denied")
    }

    // MARK: - 4. Headless Reconciler, Strengthened A Provenance & Approval Gates

    private final class MockHostControlTransport: AgentControlHostTransport, @unchecked Sendable {
        private let lock = NSLock()
        var currentSnapshot: AgentControlSnapshot?
        var lastReport: AgentControlPutReportedRequest?
        var failReports = false
        var loseReportResponse = false
        var forcedError: (status: Int, code: String)?
        var publishedDeviceMetas: [(rev: Int64, epoch: Int, metadata: AgentControlDeviceMetadata)] = []
        var publishedReports: [(agentId: String, state: AgentControlAgentState?, agentNpub: String?, epoch: Int, rev: Int64, payload: AgentControlReportedPayload)] = []
        var decryptKey: Data
        var ownerNpub: String
        var deviceNpub: String

        init(ownerNpub: String, deviceNpub: String, key: Data) {
            self.ownerNpub = ownerNpub
            self.deviceNpub = deviceNpub
            self.decryptKey = key
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            let method = (request.httpMethod ?? "GET").uppercased()
            // Verify direct NIP-98 header signed by device_npub.
            let auth = try #require(request.value(forHTTPHeaderField: "Authorization"))
            #expect(auth.hasPrefix("Nostr "))
            let authEvent = try JSONDecoder().decode(NostrEvent.self, from: try #require(Data(base64Encoded: String(auth.dropFirst(6)))))
            #expect(NostrSerialization.verify(authEvent))
            #expect(NostrKeys.npub(publicKeyHex: authEvent.pubkey) == deviceNpub)

            return try lock.withLock {
                if let forcedError {
                    return (
                        Data(#"{"code":"\#(forcedError.code)"}"#.utf8),
                        HTTPURLResponse(url: url, statusCode: forcedError.status, httpVersion: "HTTP/1.1", headerFields: nil)!
                    )
                }
                if method == "GET", url.path == "/api/v5/agent-control" {
                    let snap = try #require(currentSnapshot)
                    return (try JSONEncoder().encode(snap), HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                if method == "PUT", url.path.hasPrefix("/api/v5/agent-control/devices/") {
                    let req = try JSONDecoder().decode(AgentControlUpsertDeviceRequest.self, from: try #require(request.httpBody))
                    let rev = req.expectedRev + 1
                    _ = try AgentControlCrypto.verifySlotProof(
                        req.metaSig, envelope: req.metaEnc, ownerNpub: ownerNpub,
                        slot: .device, subjectId: deviceNpub, epoch: req.metaEnc.epoch, rev: rev, expectedSignerNpub: deviceNpub
                    )
                    let aad = try AgentControlAAD(ownerNpub: ownerNpub, epoch: req.metaEnc.epoch, slot: .device, subjectId: deviceNpub, rev: rev)
                    let plain = try AgentControlCrypto.open(req.metaEnc, key: decryptKey, aad: aad)
                    let meta = try JSONDecoder().decode(AgentControlDeviceMetadata.self, from: plain)
                    publishedDeviceMetas.append((rev, req.metaEnc.epoch, meta))
                    return (Data(#"{"ok":true}"#.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                if method == "PUT", url.path.hasPrefix("/api/v5/agent-control/agents/"), url.path.hasSuffix("/reported") {
                    if failReports { throw URLError(.notConnectedToInternet) }
                    let agentId = String(url.path.dropFirst("/api/v5/agent-control/agents/".count).dropLast("/reported".count))
                    let req = try JSONDecoder().decode(AgentControlPutReportedRequest.self, from: try #require(request.httpBody))
                    let rev = req.expectedReportedRev + 1
                    _ = try AgentControlCrypto.verifySlotProof(
                        req.reportedSig, envelope: req.reportedEnc, ownerNpub: ownerNpub,
                        slot: .reported, subjectId: agentId, epoch: req.reportedEnc.epoch, rev: rev,
                        deviceNpub: deviceNpub, expectedSignerNpub: deviceNpub
                    )
                    let aad = try AgentControlAAD(ownerNpub: ownerNpub, epoch: req.reportedEnc.epoch, slot: .reported, subjectId: agentId, rev: rev)
                    let plain = try AgentControlCrypto.open(req.reportedEnc, key: decryptKey, aad: aad)
                    let payload = try JSONDecoder().decode(AgentControlReportedPayload.self, from: plain)
                    lastReport = req
                    publishedReports.append((agentId, req.state, req.agentNpub, req.reportedEnc.epoch, rev, payload))
                    if loseReportResponse { throw URLError(.networkConnectionLost) }
                    return (Data(#"{"ok":true}"#.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                return (Data(#"{"code":"not_found"}"#.utf8), HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
        }

        func stream(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
            let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (http, AsyncThrowingStream { $0.finish() })
        }
    }

    private static func makeSnapshot(
        owner: (secret: Data, npub: String),
        deviceNpub: String,
        epoch: Int,
        policyRev: Int64,
        key: Data,
        delegates: [AgentControlDelegateRule],
        deviceStale: Bool = false,
        agents: [AgentControlAgentRecord]
    ) throws -> AgentControlSnapshot {
        let policy = try AgentControlDelegationPolicy(ownerNpub: owner.npub, policyRev: policyRev, delegates: delegates).normalized()
        let policySig = try AgentControlCrypto.signPolicyProof(policy: policy, secretScalar: owner.secret)
        let wrap = try AgentControlCrypto.wrapKey(key: key, ownerNpub: owner.npub, epoch: epoch, recipientNpub: deviceNpub, wrapperSecret: owner.secret)
        let deviceRow: AgentControlDeviceRecord
        if deviceStale {
            deviceRow = AgentControlDeviceRecord(deviceNpub: deviceNpub, metaEnc: nil, metaSig: nil, metaRev: 1, stale: true, revokedAt: nil)
        } else {
            let metaData = try JSONEncoder().encode(AgentControlDeviceMetadata(name: "Test Mac", hostVersion: "2.0.0"))
            let metaAAD = try AgentControlAAD(ownerNpub: owner.npub, epoch: epoch, slot: .device, subjectId: deviceNpub, rev: 1)
            let metaEnc = try AgentControlCrypto.seal(metaData, key: key, aad: metaAAD)
            let metaSig = try AgentControlCrypto.signSlotProof(envelope: metaEnc, ownerNpub: owner.npub, slot: .device, subjectId: deviceNpub, rev: 1, secretScalar: owner.secret)
            deviceRow = AgentControlDeviceRecord(deviceNpub: deviceNpub, metaEnc: metaEnc, metaSig: metaSig, metaRev: 1, stale: false, revokedAt: nil)
        }
        return AgentControlSnapshot(
            ownerNpub: owner.npub,
            currentEpoch: epoch,
            policyRev: policyRev,
            delegationPolicy: policy,
            delegationPolicySig: policySig,
            myKeyWrap: AgentControlKeyWrap(recipientNpub: deviceNpub, epoch: epoch, wrapperNpub: owner.npub, wrappedKey: wrap),
            devices: [deviceRow],
            agents: agents,
            cursor: "1"
        )
    }

    private static func sealDesiredRow(
        ownerNpub: String,
        deviceNpub: String,
        agentId: String,
        epoch: Int,
        rev: Int64,
        key: Data,
        desired: AgentControlDesiredPayload,
        signer: (secret: Data, npub: String),
        wireState: AgentControlAgentState,
        agentNpub: String? = nil,
        desiredMode: AgentControlDesiredProofMode? = nil,
        desiredSignerNpubOverride: String? = nil,
        desiredOriginSig: AgentControlProofEvent? = nil,
        reportedRev: Int64 = 0,
        previousReport: AgentControlPutReportedRequest? = nil,
        reportedStale: Bool? = nil
    ) throws -> AgentControlAgentRecord {
        let aad = try AgentControlAAD(ownerNpub: ownerNpub, epoch: epoch, slot: .desired, subjectId: agentId, rev: rev)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let enc = try AgentControlCrypto.seal(try encoder.encode(desired), key: key, aad: aad)
        let sig = try AgentControlCrypto.signSlotProof(
            envelope: enc,
            ownerNpub: ownerNpub,
            slot: .desired,
            subjectId: agentId,
            rev: rev,
            deviceNpub: deviceNpub,
            desiredMode: desiredMode,
            secretScalar: signer.secret
        )
        return AgentControlAgentRecord(
            agentId: agentId,
            deviceNpub: deviceNpub,
            agentNpub: agentNpub,
            state: wireState,
            desiredEnc: enc,
            desiredSig: sig,
            desiredSignerNpub: desiredSignerNpubOverride ?? signer.npub,
            desiredResealedByNpub: desiredOriginSig == nil ? nil : signer.npub,
            desiredOriginSig: desiredOriginSig,
            desiredRev: rev,
            reportedEnc: previousReport?.reportedEnc,
            reportedSig: previousReport?.reportedSig,
            reportedRev: reportedRev,
            reportedStale: reportedStale
        )
    }

    @Test(arguments: ["recover", "manual", "supersede", "revoked", "narrowed"])
    func recoverDurableEnableBeforeReporting(_ scenario: String) async throws {
        let root = try Self.makeTempDir("ac-enable")
        let base = try Self.makeTempDir("ac-enable-home")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: base)
        }
        let store = InMemorySecretStore()
        let first = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        try await first.bootAll(installSystemObservers: false, sweepOrphans: false)
        let owner = try Self.keyPair(0x11)
        let delegate = try Self.keyPair(0x44)
        let rule = AgentControlDelegateRule(npub: delegate.npub, scopes: [.read, .configure],
            allowedDevices: ["*"], allowHostEscalation: true)
        let device = try await first.ensureDeviceIdentity()
        let key = SyncCipher.randomKey()
        let transport = MockHostControlTransport(ownerNpub: owner.npub, deviceNpub: device.npub, key: key)
        let pairing = try AgentControlPairing(origin: Self.origin, ownerNpub: owner.npub)
        let id = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        func command(_ rev: Int64, _ mode: String) throws -> AgentControlAgentRecord {
            try Self.sealDesiredRow(ownerNpub: owner.npub, deviceNpub: device.npub, agentId: id,
                epoch: 1, rev: rev, key: key, desired: .init(agentId: id, name: "Restart",
                instructions: "Verified", desiredState: mode), signer: scenario == "narrowed" && rev == 2 ? delegate : owner, wireState: .active,
                reportedRev: Int64(transport.publishedReports.count), previousReport: transport.lastReport, reportedStale: false)
        }
        func snapshot(_ row: AgentControlAgentRecord) throws -> AgentControlSnapshot {
            try Self.makeSnapshot(owner: owner, deviceNpub: device.npub, epoch: 1, policyRev: 1,
                                  key: key, delegates: [rule], agents: [row])
        }
        let db = try await first.engine(id: "primary").db
        let client = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing, database: db, transport: transport)
        let sync = AgentControlPlaneReconciler(registry: first, client: client, hostDB: db)
        transport.currentSnapshot = try snapshot(command(1, "stopped"))
        _ = try await sync.reconcileSnapshot(try await client.fetchSnapshot())
        let before = try await first.engine(id: id)
        try #require(try before.db.desiredState() == .stopped)

        // Abort the first engine enable write after the host's durable apply.
        func sql(_ statement: String) throws {
            var conn: OpaquePointer?
            try #require(sqlite3_open(before.db.path, &conn) == SQLITE_OK)
            defer { sqlite3_close(conn) }
            try #require(sqlite3_exec(conn, statement, nil, nil, nil) == SQLITE_OK)
        }
        try sql("""
            CREATE TRIGGER interrupt_enable BEFORE INSERT ON settings
            WHEN NEW.key='desired_state' AND NEW.value='enabled'
            BEGIN SELECT RAISE(ABORT, 'simulated crash before start'); END
            """)
        let enable = try command(2, "enabled")
        transport.currentSnapshot = try snapshot(enable)
        _ = try await sync.reconcileSnapshot(try await client.fetchSnapshot())
        let intent = try await sync.loadAppliedState(agentId: id)
        #expect(intent?.eventId == enable.desiredSig.id)
        #expect(intent?.activationStopGeneration != nil)
        #expect(transport.publishedReports.count == 1)
        #expect(try before.db.desiredState() == .stopped)
        try sql("DROP TRIGGER interrupt_enable")
        if scenario == "manual" { try await before.stop() }
        await first.shutdownAll()

        let second = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        try await second.bootAll(installSystemObservers: false, sweepOrphans: false)
        let engine = try await second.engine(id: id)
        let reopened = try await second.engine(id: "primary").db
        let restored = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing, database: reopened, transport: transport)
        let replay = AgentControlPlaneReconciler(registry: second, client: restored, hostDB: reopened)
        func starts() throws -> Int {
            try engine.db.recentLogs().filter { $0.message.contains("Starting local agent") }.count
        }
        let verified = try await restored.fetchSnapshot()
        #expect(try starts() == 0)
        if scenario == "narrowed" {
            let readOnly = AgentControlDelegateRule(npub: delegate.npub, scopes: [.read],
                allowedDevices: ["*"], allowHostEscalation: false)
            transport.currentSnapshot = try Self.makeSnapshot(owner: owner, deviceNpub: device.npub, epoch: 1,
                policyRev: 2, key: key, delegates: [readOnly], agents: [enable])
            let denied = try await replay.reconcileSnapshot(try await restored.fetchSnapshot())
            #expect(denied.ignoredAgentIds == [id])
            await #expect(throws: (any Error).self) { _ = try await replay.reconcileSnapshot(verified) }
            #expect(transport.publishedReports.count == 1)
        } else if scenario == "revoked" {
            transport.forcedError = (403, "device_revoked")
            await #expect(throws: (any Error).self) { _ = try await restored.fetchSnapshot() }
            await #expect(throws: (any Error).self) { _ = try await replay.reconcileSnapshot(verified) }
        } else if scenario == "supersede" {
            transport.currentSnapshot = try snapshot(command(3, "stopped"))
            _ = try await replay.reconcileSnapshot(try await restored.fetchSnapshot())
            _ = try await replay.reconcileSnapshot(verified)
        } else if scenario == "manual" {
            _ = try await replay.reconcileSnapshot(verified)
            _ = try await replay.reconcileSnapshot(verified)
            #expect(transport.publishedReports.count == 1)
        } else {
            transport.loseReportResponse = true
            let failure = try await replay.reconcileSnapshot(verified)
            #expect(failure.needsReportRetry)
            #expect(try engine.db.desiredState() == .enabled)
            #expect(try await replay.loadAppliedState(agentId: id)?.activationStopGeneration == nil)
            transport.loseReportResponse = false
            let committed = try #require(transport.lastReport)
            let advanced = AgentControlAgentRecord(agentId: id, deviceNpub: device.npub, agentNpub: committed.agentNpub,
                state: .active, desiredEnc: enable.desiredEnc, desiredSig: enable.desiredSig,
                desiredSignerNpub: owner.npub, desiredRev: 2, reportedEnc: committed.reportedEnc,
                reportedSig: committed.reportedSig, reportedRev: 2, reportedStale: false)
            transport.currentSnapshot = try snapshot(advanced)
            let fresh = try await restored.fetchSnapshot()
            _ = try await replay.reconcileSnapshot(fresh)
            #expect(transport.publishedReports.map { $0.rev } == [1, 2, 3])
            #expect(transport.publishedReports.map { $0.payload.appliedDesiredRev } == [1, 2, 2])
            try await engine.stop()
            _ = try await replay.reconcileSnapshot(fresh)
            #expect(transport.publishedReports.count == 3)
        }
        #expect(try starts() == (scenario == "recover" ? 1 : 0))
        #expect(try engine.db.desiredState() == .stopped)
        await second.shutdownAll()
    }

    enum EnrollmentScenario: Sendable { case uninterrupted, stop, stopAndRestart, edited, editedAfterStop, emptyOwner, escalatingDelegate }

    @Test(arguments: [EnrollmentScenario.uninterrupted, .stop, .stopAndRestart, .edited, .editedAfterStop, .emptyOwner, .escalatingDelegate])
    func interruptedProvisioningAndSameEpochReportRetry(_ scenario: EnrollmentScenario) async throws {
        let root = try Self.makeTempDir("ac-retry")
        let base = try Self.makeTempDir("ac-retry-home")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: base)
        }
        let store = InMemorySecretStore()
        let first = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        try await first.bootAll(installSystemObservers: false, sweepOrphans: false)
        let owner = try Self.keyPair(0x11)
        let device = try await first.ensureDeviceIdentity()
        let key = SyncCipher.randomKey()
        let transport = MockHostControlTransport(ownerNpub: owner.npub, deviceNpub: device.npub, key: key)
        let pairing = try AgentControlPairing(origin: Self.origin, ownerNpub: owner.npub)
        let db = try await first.engine(id: "primary").db
        let client = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing, database: db, transport: transport)
        let id = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let delegate = try Self.keyPair(0x44)
        let rule = AgentControlDelegateRule(npub: delegate.npub, scopes: [.read, .configure, .createAgent],
            allowedDevices: ["*"], allowHostEscalation: true)
        func snapshot(_ rev: Int64, _ text: String, state: AgentControlAgentState = .active, folder: String = "") throws -> AgentControlSnapshot {
            let desired = AgentControlDesiredPayload(agentId: id, name: "Recover", instructions: text, workingFolder: folder,
                workspaces: scenario == .emptyOwner && rev == 2 ? [] : [.init(origin: Self.origin, workspaceId: Self.workspaceA, trustedAuthors: [owner.npub])])
            let row = try Self.sealDesiredRow(ownerNpub: owner.npub, deviceNpub: device.npub, agentId: id,
                epoch: 1, rev: rev, key: key, desired: desired, signer: scenario == .escalatingDelegate && rev == 2 ? delegate : owner, wireState: state,
                agentNpub: transport.lastReport?.agentNpub, reportedRev: Int64(transport.publishedReports.count), previousReport: transport.lastReport, reportedStale: false)
            return try Self.makeSnapshot(owner: owner, deviceNpub: device.npub, epoch: 1, policyRev: 1,
                                         key: key, delegates: scenario == .escalatingDelegate ? [rule] : [], agents: [row])
        }
        let initial = try snapshot(1, "Initial")
        let head = try (scenario == .edited || scenario == .editedAfterStop) ? snapshot(2, "Owner edit") : initial
        let interrupted = AgentControlPlaneReconciler(registry: first, client: client, hostDB: db) { engine, _ in
            let pending = try #require(transport.publishedReports.last)
            #expect(pending.state == .active)
            #expect(pending.agentNpub == engine.identity.npub)
            #expect(pending.payload.agentNpub == pending.agentNpub)
            #expect(pending.payload.pendingReason == "workspace_membership_required")
            let wire = try JSONEncoder().encode(pending.payload)
            let fields = try #require(JSONSerialization.jsonObject(with: wire) as? [String: Any])
            #expect(fields["pending_desired_sig_id"] as? String == head.agents.first?.desiredSig.id)
            #expect(pending.payload.appliedDesiredRev == 0)
            #expect(pending.payload.pendingDesiredRev == head.agents.first?.desiredRev)
            #expect(pending.payload.enrolledWorkspaces.isEmpty)
            throw URLError(.notConnectedToInternet)
        }
        transport.currentSnapshot = try snapshot(1, "Unsafe", folder: "../escape")
        let unsafe = try await interrupted.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(unsafe.ignoredAgentIds == [id])
        #expect(await first.record(controlPlaneAgentId: id) == nil)
        transport.currentSnapshot = initial
        transport.failReports = true
        let blocked = try await interrupted.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(blocked.needsReportRetry)
        #expect(transport.publishedReports.isEmpty)
        if scenario == .emptyOwner || scenario == .escalatingDelegate {
            let original = try await first.engine(id: id)
            try await original.stop()
            await first.shutdownAll()
            transport.failReports = false
            transport.currentSnapshot = try snapshot(2, "Revised")
            let host = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
            try await host.bootAll(installSystemObservers: false, sweepOrphans: false)
            let primary = try await host.engine(id: "primary").db
            let restored = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing,
                database: primary, transport: transport)
            let sync = AgentControlPlaneReconciler(registry: host, client: restored, hostDB: primary) { engine, binding in
                try engine.db.saveBinding(binding)
                return binding
            }
            let retained = try await host.engine(id: id)
            for _ in 0..<2 {
                _ = try await sync.reconcileSnapshot(try await restored.fetchSnapshot())
                #expect(try await sync.loadAppliedState(agentId: id)?.appliedDesiredRev == 2)
                #expect(transport.publishedReports.isEmpty)
                #expect(try retained.db.desiredState() == .stopped)
            }
            await host.shutdownAll()
            return
        }
        if scenario == .edited || scenario == .editedAfterStop {
            let existing = try await first.engine(id: id)
            let old = try #require(await first.record(id: id)?.provisioning)
            #expect(old.revision == 1)
            #expect(try existing.db.getSetting("control_plane_quarantine") == "1")
            #expect(try existing.db.listBindings().isEmpty)
            if scenario == .editedAfterStop { try await existing.stop() }
            transport.currentSnapshot = head
        }
        transport.failReports = false
        transport.loseReportResponse = scenario == .uninterrupted
        let waiting = try await interrupted.reconcileSnapshot(try await client.fetchSnapshot())
        transport.loseReportResponse = false
        #expect(waiting.needsReportRetry)
        #expect(transport.publishedReports.count == 1)
        let original = try await first.engine(id: id)
        let home = try #require(await first.record(controlPlaneAgentId: id)?.baseFolder)
        #expect(!home.isEmpty)
        #expect(try await interrupted.loadAppliedState(agentId: id) == nil)
        await #expect(throws: (any Error).self) { try await original.start() }
        await first.shutdownAll()

        let second = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        try await second.bootAll(installSystemObservers: false, sweepOrphans: false)
        let recovered = try await second.engine(id: id)
        #expect(recovered.identity.npub == original.identity.npub)
        let reopened = try await second.engine(id: "primary").db
        let restored = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing, database: reopened, transport: transport)
        func restart() -> AgentControlPlaneReconciler {
            AgentControlPlaneReconciler(registry: second, client: restored, hostDB: reopened) { engine, binding in
                try engine.db.saveBinding(binding)
                return binding
            }
        }
        let sync = restart()
        transport.currentSnapshot = try snapshot(1, "Substituted")
        let rejected = try await sync.reconcileSnapshot(try await restored.fetchSnapshot())
        #expect(rejected.ignoredAgentIds == [id])
        await #expect(throws: (any Error).self) { try await recovered.start() }
        let pending = try #require(transport.lastReport)
        let creation = try #require(head.agents.first)
        let confirmed = AgentControlAgentRecord(agentId: id, deviceNpub: device.npub, agentNpub: pending.agentNpub,
            state: .active, desiredEnc: creation.desiredEnc, desiredSig: creation.desiredSig,
            desiredSignerNpub: owner.npub, desiredRev: creation.desiredRev, reportedEnc: pending.reportedEnc,
            reportedSig: pending.reportedSig, reportedRev: 1, reportedStale: false)
        transport.currentSnapshot = try Self.makeSnapshot(owner: owner, deviceNpub: device.npub, epoch: 1,
            policyRev: 1, key: key, delegates: [], agents: [confirmed])
        let denied = AgentControlPlaneReconciler(registry: second, client: restored, hostDB: reopened) { _, _ in
            throw LocalAgentError.accessRevoked(code: "workspace_membership_required", message: "Denied")
        }
        let receiptKey = AgentControlPlaneReconciler.reportConfirmationKey(
            origin: pairing.origin, ownerNpub: owner.npub, deviceNpub: device.npub, agentId: id)
        if scenario == .uninterrupted {
            #expect(try reopened.getSetting(receiptKey) == "")
        } else {
            try reopened.setSetting(receiptKey, value: "membership:1:\(creation.desiredSig.id):1")
        }
        let retry = try await denied.reconcileSnapshot(try await restored.fetchSnapshot())
        #expect(retry.needsReportRetry)
        #expect(transport.publishedReports.count == 1)
        #expect(transport.lastReport == pending)
        #expect(try reopened.getSetting(receiptKey) == "membership-v2:1:\(creation.desiredSig.id):1")
        // Even a current receipt cannot authorize a substituted report.
        if scenario == .uninterrupted {
            let valid = transport.currentSnapshot
            let aad = try AgentControlAAD(ownerNpub: owner.npub, epoch: 1, slot: .reported, subjectId: id, rev: 1)
            for mismatch in ["signature", "desired", "identity", "reason", "stale", "revision"] {
                var payload = try #require(transport.publishedReports.first?.payload)
                if mismatch == "desired" { payload.pendingDesiredSigId = String(repeating: "0", count: 64) }
                if mismatch == "identity" { payload.agentNpub = owner.npub }
                if mismatch == "reason" { payload.pendingReason = nil }
                let enc = try AgentControlCrypto.seal(JSONEncoder().encode(payload), key: key, aad: aad)
                let sig = try device.signControlPlaneSlotProof(envelope: enc, ownerNpub: owner.npub,
                    slot: .reported, subjectId: id, rev: 1, deviceNpub: device.npub)
                let row = AgentControlAgentRecord(agentId: id, deviceNpub: device.npub, agentNpub: pending.agentNpub,
                    state: .active, desiredEnc: creation.desiredEnc, desiredSig: creation.desiredSig,
                    desiredSignerNpub: owner.npub, desiredRev: 1, reportedEnc: enc,
                    reportedSig: mismatch == "signature" ? pending.reportedSig : sig,
                    reportedRev: mismatch == "revision" ? 2 : 1, reportedStale: mismatch == "stale")
                transport.currentSnapshot = try Self.makeSnapshot(owner: owner, deviceNpub: device.npub,
                    epoch: 1, policyRev: 1, key: key, delegates: [], agents: [row])
                let refused = try await sync.reconcileSnapshot(try await restored.fetchSnapshot())
                #expect(refused.needsReportRetry)
                #expect(try recovered.db.listBindings().isEmpty)
                #expect(transport.publishedReports.count == 1)
            }
            transport.currentSnapshot = valid
        }
        #expect(try await denied.loadAppliedState(agentId: id) == nil)
        await #expect(throws: (any Error).self) { try await recovered.start() }
        if scenario != .uninterrupted && scenario != .edited {
            if scenario != .editedAfterStop { try await recovered.stop() }
            let host: LocalAgentRegistry
            if scenario == .stopAndRestart {
                await second.shutdownAll()
                host = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
                try await host.bootAll(installSystemObservers: false, sweepOrphans: false)
            } else {
                host = second
            }
            let primary = try await host.engine(id: "primary").db
            let approved = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing,
                                                   database: primary, transport: transport)
            let retrySync = AgentControlPlaneReconciler(registry: host, client: approved, hostDB: primary) { engine, binding in
                try engine.db.saveBinding(binding)
                return binding
            }
            let retained = try await host.engine(id: id)
            for _ in 0..<2 {
                _ = try await retrySync.reconcileSnapshot(try await approved.fetchSnapshot())
                #expect(try retained.db.listBindings().count == 1)
                #expect(try retained.db.desiredState() == .stopped)
                #expect(transport.publishedReports.count == 1)
            }
            await host.shutdownAll()
            return
        }
        let applied = try await sync.reconcileSnapshot(try await restored.fetchSnapshot())
        #expect(transport.publishedReports.last?.rev == 2)
        #expect(transport.publishedReports.last?.payload.pendingDesiredSigId == nil)
        #expect(transport.publishedReports.last?.payload.pendingReason == nil)
        #expect(transport.publishedReports.last?.payload.appliedDesiredRev == creation.desiredRev)
        #expect(applied.appliedAgentIds == [id])
        #expect(try recovered.db.listBindings().count == 1)
        #expect(try recovered.db.desiredState() == .enabled)
        if scenario == .edited {
            #expect(try recovered.db.getSetting("control_plane_instructions") == "Owner edit")
            #expect(await second.record(controlPlaneAgentId: id)?.baseFolder == home)
            await second.shutdownAll()
            return
        }
        for rev: Int64 in [2, 3] {
            let state: AgentControlAgentState = rev == 2 ? .active : .pendingOwnerApproval
            transport.currentSnapshot = try snapshot(rev, "Edit " + String(rev), state: state)
            let verified = try await restored.fetchSnapshot()
            #expect(verified.snapshot.agents.first?.reportedEnc?.epoch == 1)
            transport.failReports = true
            let failed = try await sync.reconcileSnapshot(verified)
            #expect(failed.needsReportRetry)
            transport.failReports = false
            _ = try await restart().reconcileSnapshot(verified)
            #expect(transport.publishedReports.last?.state == state)
            #expect(transport.publishedReports.last?.rev == rev + 1)
            #expect(transport.publishedReports.last?.payload.appliedDesiredRev == 2)
            _ = try await restart().reconcileSnapshot(verified)
            #expect(transport.publishedReports.count == Int(rev + 1))
        }
        #expect(transport.publishedReports.last?.payload.pendingDesiredRev == 3)
        #expect(try recovered.db.getSetting("control_plane_instructions") == "Edit 2")
        #expect(await second.record(controlPlaneAgentId: id)?.baseFolder == home)
        await second.shutdownAll()
    }

    @Test func headlessReconcilerEnforcesStrengthenedAProvenanceAndApprovalGates() async throws {
        let root = try Self.makeTempDir("ac-host")
        let base = try Self.makeTempDir("ac-homes")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: base)
        }
        let store = InMemorySecretStore()
        let registry = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        defer { Task { await registry.shutdownAll() } }

        let owner = try Self.keyPair(0x11)
        let cos = try Self.keyPair(0x44)
        let deviceIdentity = try await registry.ensureDeviceIdentity()
        let hostDB = try await registry.engine(id: "primary").db

        let key1 = SyncCipher.randomKey()
        let transport = MockHostControlTransport(ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, key: key1)
        let pairing = try AgentControlPairing(origin: Self.origin, ownerNpub: owner.npub)
        let client = AgentControlPlaneClient(deviceIdentity: deviceIdentity, pairing: pairing, database: hostDB, transport: transport)
        let reconciler = AgentControlPlaneReconciler(registry: registry, client: client, hostDB: hostDB) { engine, binding in
            try engine.db.saveBinding(binding)
            return binding
        }

        let cosRule = AgentControlDelegateRule(npub: cos.npub, scopes: [.read, .configure, .createAgent], allowedDevices: ["*"], allowHostEscalation: false)

        // --- Case A: Owner creates an active agent headlessly (with multi-app workspace binding) ---
        let activeId = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let activeDesired = AgentControlDesiredPayload(
            agentId: activeId,
            name: "Grug",
            instructions: "Keep it simple",
            desiredState: "enabled",
            providerMode: "byo_cli_sdk",
            cliKind: "antigravity",
            modelId: "gemini-4-neon-high",
            internetMode: "off",
            workspaces: [
                .init(origin: Self.origin, workspaceId: Self.workspaceA, trustedAuthors: [owner.npub], allowedApps: [Self.appAmbulando, Self.appAlexandria]),
            ]
        )
        let activeRow1 = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, agentId: activeId,
            epoch: 1, rev: 1, key: key1, desired: activeDesired, signer: owner, wireState: .active
        )

        // --- Case B: Delegate proposes a NEW agent with allow_host_escalation=false, AND server strips state to "active"! ---
        let pendingId = "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff"
        let pendingDesired = AgentControlDesiredPayload(
            agentId: pendingId,
            name: "Scout",
            instructions: "Watch news",
            internetMode: "always"
        )
        // Server lies and sets wireState = .active before rotation — host MUST STILL hold pending!
        let pendingRow1 = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, agentId: pendingId,
            epoch: 1, rev: 1, key: key1, desired: pendingDesired, signer: cos, wireState: .active
        )

        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: deviceIdentity.npub, epoch: 1, policyRev: 1, key: key1,
            delegates: [cosRule], agents: [activeRow1, pendingRow1]
        )
        let verified1 = try await client.fetchSnapshot()
        let out1 = try await reconciler.reconcileSnapshot(verified1)

        #expect(out1.appliedAgentIds == [activeId])
        #expect(out1.pendingApprovalAgentIds == [pendingId])
        // Pending agent MUST NOT be provisioned locally!
        #expect(await registry.record(controlPlaneAgentId: pendingId) == nil)
        // Active agent provisioned with multi-app binding!
        let grugEngine = try await registry.engine(id: activeId)
        let grugBindings = try grugEngine.db.listBindings()
        #expect(grugBindings.count == 1)
        #expect(grugBindings[0].appNpub.isEmpty)
        #expect(grugBindings[0].allowedApps == [Self.appAmbulando, Self.appAlexandria])
        #expect(transport.publishedReports.contains { $0.agentId == pendingId && $0.state == .pendingOwnerApproval && $0.payload.pendingReason == "owner_approval_required_create" })

        // --- Case C: Delegate non-escalating edit on Grug applies immediately; escalating edit held pending! ---
        var nonEscalating = activeDesired
        nonEscalating.instructions = "Even simpler instructions"
        let grugRev2 = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, agentId: activeId,
            epoch: 1, rev: 2, key: key1, desired: nonEscalating, signer: cos, wireState: .active, reportedRev: 1
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: deviceIdentity.npub, epoch: 1, policyRev: 1, key: key1,
            delegates: [cosRule], agents: [grugRev2, pendingRow1]
        )
        let out2 = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(out2.appliedAgentIds == [activeId])
        #expect(try grugEngine.db.getSetting("control_plane_instructions") == "Even simpler instructions")

        let context = try await grugEngine.sessionContext("Run", explicitWorkDir: nil, folders: [])
        #expect(context.1.contains(nonEscalating.instructions))
        #expect(!context.1.contains(activeDesired.instructions))
        var narrowed = grugBindings[0]
        narrowed.allowedApps = [Self.appAmbulando]
        try grugEngine.db.saveBinding(narrowed)
        var escalating = nonEscalating
        escalating.instructions = "Do not restore revoked apps"
        let grugRev3 = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, agentId: activeId,
            epoch: 1, rev: 3, key: key1, desired: escalating, signer: cos, wireState: .active, reportedRev: 2
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: deviceIdentity.npub, epoch: 1, policyRev: 1, key: key1,
            delegates: [cosRule], agents: [grugRev3, pendingRow1]
        )
        transport.failReports = true
        _ = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(try await reconciler.loadAppliedState(agentId: activeId)?.pendingProposalId == grugRev3.desiredSig.id)
        transport.failReports = false
        let out3 = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(out3.pendingApprovalAgentIds.contains(activeId))
        #expect(try grugEngine.db.listBindings().first?.allowedApps == [Self.appAmbulando])
        // Local internet permission MUST remain off!
        #expect(try !grugEngine.db.internetGrant().isCurrentlyAllowed())

        let timerId = "cccccccc-dddd-4eee-8fff-aaaaaaaaaaaa"
        var timed = AgentControlDesiredPayload(agentId: timerId, name: "Timed", instructions: "Run", internetMode: "24h")
        for rev: Int64 in 1...3 {
            timed.instructions = "Edit " + String(rev)
            let row = try Self.sealDesiredRow(ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub,
                agentId: timerId, epoch: 1, rev: rev, key: key1, desired: timed,
                signer: rev == 3 ? cos : owner, wireState: .active)
            transport.currentSnapshot = try Self.makeSnapshot(owner: owner, deviceNpub: deviceIdentity.npub,
                epoch: 1, policyRev: 1, key: key1, delegates: [cosRule], agents: [row])
            let result = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot())
            let db = try await registry.engine(id: timerId).db
            if rev == 1 {
                try db.setInternetGrant(.granted(.hours24, now: Date(timeIntervalSince1970: 100)))
            } else {
                #expect(try db.internetGrant().expiresAt == Date(timeIntervalSince1970: 86500))
                if rev == 3 { #expect(result.pendingApprovalAgentIds == [timerId]) }
            }
        }

        // --- Case D: Rotation epoch 1 -> 2 -> 3 with server stripping state to "active" on reseal! ---
        // Host MUST preserve pending latch on pendingId, NEVER treat reseal as approval, and republish stale device metadata & reports!
        let key2 = SyncCipher.randomKey()
        transport.decryptKey = key2
        let pendingReseal2 = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, agentId: pendingId,
            epoch: 2, rev: 2, key: key2, desired: pendingDesired, signer: owner,
            wireState: .active, // <-- server strips state to active!
            desiredMode: .reseal(state: .pendingOwnerApproval, originSignerNpub: cos.npub, originId: pendingRow1.desiredSig.id),
            desiredSignerNpubOverride: cos.npub,
            desiredOriginSig: pendingRow1.desiredSig,
            reportedRev: 1, reportedStale: true
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: deviceIdentity.npub, epoch: 2, policyRev: 2, key: key2,
            delegates: [cosRule], deviceStale: true, agents: [pendingReseal2]
        )
        let outRot2 = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot(), forceRepublishForEpoch: true)
        #expect(outRot2.republishedDeviceMetadata == true)
        #expect(outRot2.pendingApprovalAgentIds == [pendingId])
        #expect(await registry.record(controlPlaneAgentId: pendingId) == nil)
        #expect(transport.publishedDeviceMetas.last?.epoch == 2)

        // Repeated rotation epoch 2 -> 3 preserving original origin_id!
        let key3 = SyncCipher.randomKey()
        transport.decryptKey = key3
        let pendingReseal3 = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, agentId: pendingId,
            epoch: 3, rev: 3, key: key3, desired: pendingDesired, signer: owner,
            wireState: .pendingOwnerApproval,
            desiredMode: .reseal(state: .pendingOwnerApproval, originSignerNpub: cos.npub, originId: pendingRow1.desiredSig.id),
            desiredSignerNpubOverride: cos.npub,
            desiredOriginSig: pendingRow1.desiredSig,
            reportedRev: 2, reportedStale: true
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: deviceIdentity.npub, epoch: 3, policyRev: 3, key: key3,
            delegates: [cosRule], deviceStale: true, agents: [pendingReseal3]
        )
        let outRot3 = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot(), forceRepublishForEpoch: true)
        #expect(outRot3.pendingApprovalAgentIds == [pendingId])
        #expect(await registry.record(controlPlaneAgentId: pendingId) == nil)

        // --- Case E: Ordinary owner write (NO purpose=approve) & STALE approval (epoch 1 proposal_id) MUST BE REJECTED! ---
        let ordinaryOwnerWrite = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, agentId: pendingId,
            epoch: 3, rev: 4, key: key3, desired: pendingDesired, signer: owner,
            wireState: .active, desiredMode: .standard(state: .active), reportedRev: 3
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: deviceIdentity.npub, epoch: 3, policyRev: 3, key: key3,
            delegates: [cosRule], agents: [ordinaryOwnerWrite]
        )
        let outOrdinary = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(outOrdinary.ignoredAgentIds == [pendingId])
        #expect(await registry.record(controlPlaneAgentId: pendingId) == nil)

        let staleApprove = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, agentId: pendingId,
            epoch: 3, rev: 4, key: key3, desired: pendingDesired, signer: owner,
            wireState: .active, desiredMode: .approve(proposalId: pendingRow1.desiredSig.id), // stale epoch 1 ID!
            reportedRev: 3
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: deviceIdentity.npub, epoch: 3, policyRev: 3, key: key3,
            delegates: [cosRule], agents: [staleApprove]
        )
        let outStale = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(outStale.ignoredAgentIds == [pendingId])
        #expect(await registry.record(controlPlaneAgentId: pendingId) == nil)

        for rev: Int64 in [4, 5] {
            var changed = pendingDesired
            if rev == 4 { changed.instructions += " substituted" }
            let bad = try Self.sealDesiredRow(ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub,
                agentId: pendingId, epoch: 3, rev: rev, key: key3, desired: changed, signer: owner,
                wireState: .active, desiredMode: .approve(proposalId: pendingReseal3.desiredSig.id))
            transport.currentSnapshot = try Self.makeSnapshot(owner: owner, deviceNpub: deviceIdentity.npub,
                epoch: 3, policyRev: 3, key: key3, delegates: [cosRule], agents: [bad])
            let rejected = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot())
            #expect(rejected.ignoredAgentIds == [pendingId])
        }

        // --- Case F: Legitimate explicit owner approval with EXACT epoch 3 proposal_id provisions Scout! ---
        let validApprove = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, agentId: pendingId,
            epoch: 3, rev: 4, key: key3, desired: pendingDesired, signer: owner,
            wireState: .active, desiredMode: .approve(proposalId: pendingReseal3.desiredSig.id),
            reportedRev: 3
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: deviceIdentity.npub, epoch: 3, policyRev: 3, key: key3,
            delegates: [cosRule], agents: [validApprove]
        )
        let empty = try LocalAgentDatabase(path: root.appendingPathComponent("empty.sqlite").path)
        let noLatch = AgentControlPlaneReconciler(registry: registry, client: client, hostDB: empty)
        let absent = try await noLatch.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(absent.ignoredAgentIds == [pendingId])
        let outApprove = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(outApprove.appliedAgentIds == [pendingId])
        let scoutRecord = try #require(await registry.record(controlPlaneAgentId: pendingId))
        #expect(scoutRecord.name == "Scout")
        let scoutEngine = try await registry.engine(id: pendingId)
        #expect(try scoutEngine.db.internetGrant().mode == .always)

        // --- Case G: Active continuity across rotation epoch 3 -> 4 (Scout stays active and republishes reported!) ---
        let key4 = SyncCipher.randomKey()
        transport.decryptKey = key4
        let scoutReseal4 = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, agentId: pendingId,
            epoch: 4, rev: 5, key: key4, desired: pendingDesired, signer: owner,
            wireState: .active,
            desiredMode: .reseal(state: .active, originSignerNpub: owner.npub, originId: validApprove.desiredSig.id),
            desiredSignerNpubOverride: owner.npub,
            desiredOriginSig: validApprove.desiredSig,
            reportedRev: 4, reportedStale: true
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: deviceIdentity.npub, epoch: 4, policyRev: 4, key: key4,
            delegates: [cosRule], agents: [scoutReseal4]
        )
        let outContinuity = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot(), forceRepublishForEpoch: true)
        #expect(outContinuity.republishedReportedAgentIds == [pendingId])
        #expect(transport.publishedReports.last?.epoch == 4)
        #expect(transport.publishedReports.last?.state == .active)

        // Miss removal at epoch 4, reconnect at epoch 5 with only the new key.
        let removed = try Self.sealDesiredRow(ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub,
            agentId: pendingId, epoch: 4, rev: 6, key: key4, desired: pendingDesired, signer: owner,
            wireState: .removed, desiredMode: .standard(state: .removed))
        let key5 = SyncCipher.randomKey()
        transport.decryptKey = key5
        transport.currentSnapshot = try Self.makeSnapshot(owner: owner, deviceNpub: deviceIdentity.npub,
            epoch: 5, policyRev: 5, key: key5, delegates: [cosRule], agents: [removed])
        let removal = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(removal.removedAgentIds == [pendingId])
        #expect(await registry.record(controlPlaneAgentId: pendingId) == nil)
        let restarted = AgentControlPlaneReconciler(registry: registry, client: client, hostDB: hostDB)
        _ = try await restarted.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(transport.publishedReports.filter { $0.state == .removed }.count == 1)
        let replay = try Self.sealDesiredRow(ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub,
            agentId: pendingId, epoch: 5, rev: 4, key: key5, desired: pendingDesired, signer: owner, wireState: .active)
        transport.currentSnapshot = try Self.makeSnapshot(owner: owner, deviceNpub: deviceIdentity.npub,
            epoch: 5, policyRev: 5, key: key5, delegates: [cosRule], agents: [replay])
        let replayed = try await restarted.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(replayed.ignoredAgentIds == [pendingId])

        // --- Case H: Rollback of epoch 4 -> 3 fails closed! ---
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: deviceIdentity.npub, epoch: 3, policyRev: 4, key: key3,
            delegates: [cosRule], agents: [validApprove]
        )
        await #expect(throws: AgentControlCryptoError.rollbackDetected(field: "current_epoch", incoming: 3, floor: 5)) {
            _ = try await client.fetchSnapshot()
        }
    }

    @Test func fragmentedStreamPreservesDelimitersAndBoundsIncompleteFrames() throws {
        let chunks = ["event: ready\r", "\nda", "ta: {}\r\n\r", "\nevent: event\n", "data: {}\n", "\n",
                      "event: error\ndata: {\"code\":\"access_revoked\"}\n", "\r"]
        var decoder = ControlStreamDecoder()
        var lines = [String]()
        for chunk in chunks {
            for byte in chunk.utf8 {
                if let line = try decoder.consume(byte) { lines.append(line) }
            }
        }
        #expect(lines == ["event: ready", "data: {}", "", "event: event", "data: {}", "",
                          "event: error", "data: {\"code\":\"access_revoked\"}"])
        // Neither a partial line nor complete data lines without a blank line dispatch at EOF.
        #expect(lines.filter { $0.isEmpty }.count == 2)
        for fragment in ["x", "data: x\n"] {
            var bounded = ControlStreamDecoder()
            #expect(throws: URLError.self) {
                for _ in 0...ControlStreamDecoder.limit {
                    for byte in fragment.utf8 { _ = try bounded.consume(byte) }
                }
            }
        }
    }

    // Keep the SSE response open until teardown. Only the wake-triggered second
    // snapshot releases the revocation frame, so EOF cannot drive either event.
    private final class StreamServer: @unchecked Sendable {
        private let queue = DispatchQueue(label: "agent-control.loopback")
        private let listener: NWListener
        private var streams: [NWConnection] = []
        private var snapshots = 0
        private var delayed: NWConnection?
        func releaseDelayedSnapshot() {
            queue.sync {
                if let delayed { respond(delayed, body) }
            }
        }

        private func respond(_ connection: NWConnection, _ payload: Data) {
            let headers = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(headers.utf8) + payload, completion: .contentProcessed { _ in connection.cancel() })
        }
        private let body: Data
        private let noWrap: Data
        var counts: (Int, Int) { queue.sync { (streams.count, snapshots) } }

        init(_ snapshot: AgentControlSnapshot) throws {
            body = try JSONEncoder().encode(snapshot)
            var obj = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            obj.removeValue(forKey: "my_key_wrap")
            noWrap = try JSONSerialization.data(withJSONObject: obj)
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            listener = try NWListener(using: params)
        }

        func start() async throws -> String {
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                connection.start(queue: self.queue)
                self.read(connection, Data())
            }
            listener.start(queue: queue)
            for _ in 0..<200 {
                if let port = listener.port, port.rawValue != 0 { return "http://127.0.0.1:\(port.rawValue)" }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw URLError(.timedOut)
        }

        func stop() {
            queue.sync {
                listener.cancel()
                delayed?.cancel()
                streams.forEach { $0.cancel() }
            }
        }

        private func read(_ connection: NWConnection, _ prefix: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] bytes, _, _, _ in
                guard let self, let bytes, prefix.count < 16384 else { connection.cancel(); return }
                let request = prefix + bytes
                guard request.range(of: Data("\r\n\r\n".utf8)) != nil else {
                    self.read(connection, request)
                    return
                }
                if request.starts(with: "GET /api/v5/agent-control/stream?".utf8) {
                    self.streams.append(connection)
                    let headers = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
                    let wake = "event: ready\ndata: {\"cursor\":1}\n\nid: 2\nevent: event\ndata: {\"cursor\":2,\"event_type\":\"agent_desired\"}\n\n"
                    connection.send(content: Data((headers + wake).utf8), completion: .idempotent)
                } else if request.starts(with: "PUT ".utf8) {
                    self.respond(connection, Data("{}".utf8))
                } else {
                    self.snapshots += 1
                    if self.snapshots < 3 {
                        self.respond(connection, self.snapshots == 1 ? self.body : self.noWrap)
                    } else {
                        self.delayed = connection
                        let revoke = "event: error\ndata: {\"code\":\"access_revoked\"}\n\n"
                        self.streams.first?.send(content: Data(revoke.utf8), completion: .idempotent)
                    }
                }
            }
        }
    }

    @Test func openURLSessionStreamWakesAndRevokesWithoutReconnect() async throws {
        let root = try Self.makeTempDir("ac-stream")
        defer { try? FileManager.default.removeItem(at: root) }
        let base = try Self.makeTempDir("ac-stream-base")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = InMemorySecretStore()
        let registry = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let device = try await registry.ensureDeviceIdentity()
        let owner = try Self.keyPair(0x33)
        let key = SyncCipher.randomKey()
        let id = "eeeeeeee-cccc-4bbb-8aaa-ffffffffffff"
        let desired = AgentControlDesiredPayload(agentId: id, name: "Held", instructions: "Verified", desiredState: "enabled")
        let row = try Self.sealDesiredRow(ownerNpub: owner.npub, deviceNpub: device.npub, agentId: id,
            epoch: 1, rev: 1, key: key, desired: desired, signer: owner, wireState: .active)
        let snapshot = try Self.makeSnapshot(owner: owner, deviceNpub: device.npub, epoch: 1,
                                             policyRev: 1, key: key, delegates: [], agents: [row])
        let server = try StreamServer(snapshot)
        defer { server.stop() }
        let origin = try await server.start()
        let db = try await registry.engine(id: "primary").db
        let pairing = try AgentControlPairing(origin: origin, ownerNpub: owner.npub)
        let client = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing, database: db,
                                             transport: URLSessionAgentControlHostTransport())
        let sync = AgentControlPlaneReconciler(registry: registry, client: client, hostDB: db)
        await sync.start()
        for _ in 0..<300 {
            if server.counts.1 == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let engine = try await registry.engine(id: id)
        try #require(try engine.db.desiredState() == .enabled)
        #expect(await client.hasCachedKey)
        // Hold a valid wrapped response across the terminal event.
        let stale = Task { try await client.fetchSnapshot() }
        for _ in 0..<300 {
            if try db.recentLogs().contains(where: { $0.message.contains("access_revoked") }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try db.recentLogs().contains { $0.message.contains("access_revoked") })
        #expect(server.counts.0 == 1)
        #expect(server.counts.1 == 3)
        #expect(await !client.hasCachedKey)
        func blocked(_ retained: LocalAgentHostEngine) async throws {
            #expect(try retained.db.desiredState() == .stopped)
            await #expect(throws: (any Error).self) { try await retained.start() }
            await #expect(throws: (any Error).self) {
                _ = try await retained.runLocalFolderTask(prompt: "Denied", folderPath: base.path, waitForCompletion: false)
            }
            #expect(try retained.db.listJobs().isEmpty)
        }
        try await blocked(engine)
        let primary = try await registry.engine(id: "primary")
        try await primary.start()
        #expect(try primary.db.desiredState() == .enabled)
        server.releaseDelayedSnapshot()
        await #expect(throws: AgentControlHostError.accessRevoked(code: "device_revoked")) {
            _ = try await stale.value
        }
        #expect(await !client.hasCachedKey)
        try await blocked(engine)
        await sync.stop()
        await registry.shutdownAll()

        let restarted = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        try await restarted.bootAll(installSystemObservers: false, sweepOrphans: false)
        let reopened = try await restarted.engine(id: "primary").db
        let fresh = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing, database: reopened)
        let replay = AgentControlPlaneReconciler(registry: restarted, client: fresh, hostDB: reopened)
        await #expect(throws: AgentControlHostError.accessRevoked(code: "device_revoked")) {
            _ = try await replay.reconcileSnapshot(.init(snapshot: snapshot, epoch: 1, key: key))
        }
        try await blocked(restarted.engine(id: id))
        #expect(server.counts.0 == 1)
        await restarted.shutdownAll()
    }

    @Test(arguments: ["device_revoked", "access_revoked", "snapshot"])
    func snapshotDenialFencesOnlyMatchingManagedAgents(_ denial: String) async throws {
        let root = try Self.makeTempDir("ac-denial")
        let base = try Self.makeTempDir("ac-denial-home")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: base)
        }
        let registry = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: InMemorySecretStore())
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let db = try await registry.engine(id: "primary").db
        let device = try await registry.ensureDeviceIdentity()
        let owner = try Self.keyPair(0x22)
        let key = SyncCipher.randomKey()
        let transport = MockHostControlTransport(ownerNpub: owner.npub, deviceNpub: device.npub, key: key)
        let id = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let row = try Self.sealDesiredRow(ownerNpub: owner.npub, deviceNpub: device.npub, agentId: id,
            epoch: 1, rev: 1, key: key, desired: .init(agentId: id, name: "Test", instructions: "Verified"),
            signer: owner, wireState: .active)
        let original = try Self.makeSnapshot(owner: owner, deviceNpub: device.npub, epoch: 1,
            policyRev: 1, key: key, delegates: [], agents: [row])
        transport.currentSnapshot = original
        let pairing = try AgentControlPairing(origin: Self.origin, ownerNpub: owner.npub)
        let client = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing, database: db, transport: transport)
        let sync = AgentControlPlaneReconciler(registry: registry, client: client, hostDB: db)
        let verified = try await client.fetchSnapshot()
        _ = try await sync.reconcileSnapshot(verified)
        let retained = try await registry.engine(id: id)
        await sync.stop()
        try await retained.start()
        #expect(try retained.db.desiredState() == .enabled)
        _ = try await client.fetchSnapshot()
        #expect(await client.hasCachedKey)

        let otherID = "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff"
        let otherPair = try AgentControlPairing(origin: "https://other.example.test", ownerNpub: owner.npub)
        let otherClient = AgentControlPlaneClient(deviceIdentity: device, pairing: otherPair, database: db, transport: transport)
        let otherSync = AgentControlPlaneReconciler(registry: registry, client: otherClient, hostDB: db)
        let otherRow = try Self.sealDesiredRow(ownerNpub: owner.npub, deviceNpub: device.npub, agentId: otherID,
            epoch: 1, rev: 1, key: key, desired: .init(agentId: otherID, name: "Other", instructions: "Independent"),
            signer: owner, wireState: .active)
        transport.currentSnapshot = try Self.makeSnapshot(owner: owner, deviceNpub: device.npub, epoch: 1,
            policyRev: 1, key: key, delegates: [], agents: [otherRow])
        _ = try await otherSync.reconcileSnapshot(try await otherClient.fetchSnapshot())
        let unrelated = try await registry.engine(id: otherID)
        if denial == "snapshot" {
            let revoked = AgentControlDeviceRecord(deviceNpub: device.npub, metaEnc: nil, metaSig: nil,
                metaRev: 1, stale: true, revokedAt: "2026-12-31T00:00:00Z")
            transport.currentSnapshot = AgentControlSnapshot(ownerNpub: owner.npub, currentEpoch: 2, policyRev: 1,
                delegationPolicy: original.delegationPolicy, delegationPolicySig: original.delegationPolicySig,
                myKeyWrap: nil, devices: [revoked], agents: [], cursor: "2")
        } else {
            transport.forcedError = (403, denial)
        }
        await #expect(throws: AgentControlHostError.accessRevoked(code: denial == "snapshot" ? "device_revoked" : denial)) {
            _ = try await client.fetchSnapshot()
        }
        #expect(await !client.hasCachedKey)
        await #expect(throws: AgentControlHostError.accessRevoked(code: "device_revoked")) {
            _ = try await sync.reconcileSnapshot(verified)
        }
        await #expect(throws: (any Error).self) { try await retained.start() }
        await #expect(throws: (any Error).self) {
            _ = try await retained.runLocalFolderTask(prompt: "Denied", folderPath: base.path, waitForCompletion: false)
        }
        #expect(try retained.db.listJobs().isEmpty)
        #expect(try retained.db.desiredState() == .stopped)
        try await unrelated.start()
        #expect(try unrelated.db.desiredState() == .enabled)
        #expect(await otherClient.hasCachedKey)
        await registry.shutdownAll()
    }

    @Test(arguments: ["allowed", "removed", "reenabled", "cancelled"])
    func restrictedRepairAtProcessBoundary(_ scenario: String) async throws {
        let root = try Self.makeTempDir("ac-spawn")
        let base = try Self.makeTempDir("ac-spawn-home")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: base)
        }
        let registry = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: InMemorySecretStore())
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let owner = try Self.keyPair(0x11)
        let device = try await registry.ensureDeviceIdentity()
        let db = try await registry.engine(id: "primary").db
        let key = SyncCipher.randomKey()
        let transport = MockHostControlTransport(ownerNpub: owner.npub, deviceNpub: device.npub, key: key)
        let pairing = try AgentControlPairing(origin: Self.origin, ownerNpub: owner.npub)
        let client = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing, database: db, transport: transport)
        let sync = AgentControlPlaneReconciler(registry: registry, client: client, hostDB: db)
        let id = "bbbbbbbb-aaaa-4ccc-8ddd-eeeeeeeeeeee"
        func snapshot(_ rev: Int64, _ state: AgentControlAgentState) throws -> AgentControlSnapshot {
            let row = try Self.sealDesiredRow(ownerNpub: owner.npub, deviceNpub: device.npub, agentId: id,
                epoch: 1, rev: rev, key: key, desired: .init(agentId: id, name: "Repair", instructions: "PRIVATE-AGENT-MARKER"),
                signer: owner, wireState: state, desiredMode: .standard(state: state))
            return try Self.makeSnapshot(owner: owner, deviceNpub: device.npub, epoch: 1, policyRev: 1,
                                         key: key, delegates: [], agents: [row])
        }
        transport.currentSnapshot = try snapshot(1, .active)
        _ = try await sync.reconcileSnapshot(try await client.fetchSnapshot())
        let engine = try await registry.engine(id: id)
        transport.currentSnapshot = try snapshot(2, .removed)
        let removal = try await client.fetchSnapshot()
        let provider = try LocalHTTPTestServer { request in
            guard request.pathAndQuery == "/chat/completions" else { return .json(404, [:]) }
            let call = ["type": "function", "function": ["name": "save_step_data",
                "arguments": #"{"data":{"confidence":75}}"#]] as RoutineObject
            return .json(200, ["choices": [["finish_reason": "tool_calls", "message": ["tool_calls": [call]]]]])
        }
        let binding = WorkspaceEnrollmentBinding(origin: provider.baseURL, workspaceId: Self.workspaceA,
            appNpub: Self.appAmbulando, agentNpub: engine.identity.npub, trustedAuthors: [owner.npub])
        try engine.db.saveBinding(binding)
        try await engine.setProviderConfig(.init(mode: .byoOpenRouter, modelId: "test/model", openRouterBaseURL: provider.baseURL))
        try await engine.setOpenRouterAPIKey("fixture")
        let expected = RoutineExpectedData(mode: .fields,
            fields: [.init(key: "confidence", label: "Confidence", type: .percentage, required: true)],
            validate: true, repairAttempts: 1)
        func uuid() -> String { UUID().uuidString.lowercased() }
        let scope = RoutineAuthority(origin: binding.origin, service: Self.appOther, workspace: binding.workspaceId,
            app: binding.appNpub, channel: uuid(), owner: owner.npub, executor: engine.identity.npub,
            installation: String(repeating: "e", count: 64), suite: RoutineMachine.suite,
            fingerprint: String(repeating: "f", count: 64), routine: uuid(), binding: uuid(), decision: uuid(),
            edition: uuid(), grant: uuid(), snapshot: String(repeating: "1", count: 64), workspaceDevice: true)
        final class Observation: @unchecked Sendable {
            let lock = NSLock()
            private var scratch: URL?
            private var launches = 0
            func prepared(_ url: URL) { lock.withLock { scratch = url } }
            func launched() { lock.withLock { launches += 1 } }
            var result: (URL?, Int) { lock.withLock { (scratch, launches) } }
        }
        let observed = Observation()
        let probe = PiDurableRunner.RepairProbe(prepared: { scratch in
            observed.prepared(scratch)
            #expect(FileManager.default.fileExists(atPath: scratch.path))
            #expect(!scratch.path.hasPrefix(base.path))
            // The Pi actor suspends here with the sandbox profile already built.
            switch scenario {
            case "removed":
                let result = try await sync.reconcileSnapshot(removal)
                #expect(result.removedAgentIds == [id])
                #expect(await registry.record(controlPlaneAgentId: id) == nil)
            case "reenabled":
                try await engine.stop()
                try await engine.start()
            case "cancelled":
                withUnsafeCurrentTask { $0?.cancel() }
            default: break
            }
        }, launched: { observed.launched() })
        let steps = StepDataServerFixture()
        let occurrence = uuid()
        let task = Task {
            try await engine.routineAgent("Extract", inputs: Data("{}".utf8), binding: binding,
                routineScope: scope, stepKey: "score", occurrence: occurrence, expectedData: expected,
                stepDataClient: steps, repairProbe: probe, piStepRunner: { _ in
                    RoutineResult(result: "First answer", data: Data(#"{"confidence":150}"#.utf8))
                })
        }
        let result = await task.result
        let (scratch, launches) = observed.result
        let path = try #require(scratch)
        #expect(!FileManager.default.fileExists(atPath: path.path))
        let allowed = scenario == "allowed"
        #expect(launches == (allowed ? 1 : 0))
        #expect(provider.requests.count == (allowed ? 1 : 0))
        if allowed {
            let answer = try result.get()
            #expect(answer.stepDataRef?.revision == 2)
            let body = try #require(provider.requests.first?.body)
            #expect(!String(decoding: body, as: UTF8.self).contains("PRIVATE-AGENT-MARKER"))
        } else if case .success = result {
            Issue.record("Invalidated repair succeeded")
        }
        await registry.shutdownAll()
    }

    @Test func daemonBootWaitsForVerifiedOwnerEditBeforeResuming() async throws {
        let root = try Self.makeTempDir("ac-reboot")
        let base = try Self.makeTempDir("ac-reboot-base")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: base)
        }
        let store = InMemorySecretStore()
        let first = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        try await first.bootAll(installSystemObservers: false, sweepOrphans: false)
        let owner = try Self.keyPair(0x33)
        let device = try await first.ensureDeviceIdentity()
        let key = SyncCipher.randomKey()
        let transport = MockHostControlTransport(ownerNpub: owner.npub, deviceNpub: device.npub, key: key)
        let id = "dddddddd-cccc-4bbb-8aaa-ffffffffffff"
        func snapshot(_ rev: Int64, _ instructions: String, state: AgentControlAgentState = .active,
                      unauthorized: Bool = false) throws -> AgentControlSnapshot {
            let desired = AgentControlDesiredPayload(agentId: id, name: "Managed", instructions: instructions, desiredState: "enabled", cliKind: "codex", internetMode: "24h")
            let row = try Self.sealDesiredRow(ownerNpub: owner.npub, deviceNpub: device.npub, agentId: id,
                epoch: 1, rev: rev, key: key, desired: desired, signer: unauthorized ? Self.keyPair(0x55) : owner,
                wireState: state, desiredMode: state == .removed ? .standard(state: .removed) : nil)
            return try Self.makeSnapshot(owner: owner, deviceNpub: device.npub, epoch: 1, policyRev: 1,
                                         key: key, delegates: [], agents: [row])
        }
        transport.currentSnapshot = try snapshot(1, "Initial instructions")
        let pairing = try await first.pairControlPlane(origin: Self.origin, ownerNpub: owner.npub, deviceNpub: try await first.deviceNpub(), startLoop: false)
        let db = try await first.engine(id: "primary").db
        let client = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing, database: db, transport: transport)
        let reconciler = AgentControlPlaneReconciler(registry: first, client: client, hostDB: db)
        _ = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(try await first.engine(id: id).db.desiredState() == .enabled)
        await first.shutdownAll()

        let second = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        try await second.bootAll(installSystemObservers: false, sweepOrphans: false)
        let engine = try await second.engine(id: id)
        #expect(try engine.db.desiredState() == .stopped)
        let work = try Self.makeTempDir("ac-launch")
        defer { try? FileManager.default.removeItem(at: work) }
        let cli = work.appendingPathComponent("codex")
        let capture = work.appendingPathComponent("received")
        try """
        #!/bin/sh
        echo "$*" > received
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"ok"}}'
        """.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        try await engine.setProviderConfig(.init(mode: .byoCLISDK, modelId: "fixture", cliKind: .codex,
                                                 cliExecutablePath: cli.path))
        func assertBlocked() async {
            await #expect(throws: (any Error).self) { try await engine.start() }
            await #expect(throws: (any Error).self) {
                _ = try await engine.runLocalFolderTask(prompt: "Blocked", folderPath: work.path)
            }
            #expect(!FileManager.default.fileExists(atPath: capture.path))
        }
        await assertBlocked()
        transport.currentSnapshot = try snapshot(2, "New headless instructions")
        await second.startControlPlaneIfPaired(transport: transport)
        for _ in 0..<200 {
            if try engine.db.desiredState() == .enabled { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await second.stopControlPlane()
        #expect(try engine.db.desiredState() == .enabled)
        func assertLaunch() async throws {
            let config = try engine.db.providerConfig()
            try #require(config.cliExecutablePath == cli.path && config.cliKind == .codex)
            let job = try await engine.runLocalFolderTask(prompt: "Launch task", folderPath: work.path)
            #expect(job.status == "completed")
            let received = try String(contentsOf: capture, encoding: .utf8)
            #expect(received.contains("Launch task"))
            #expect(received.contains("New headless instructions"))
            #expect(!received.contains("Initial instructions"))
            #expect(!received.contains("Forbidden"))
            try FileManager.default.removeItem(at: capture)
        }
        try await assertLaunch()
        let hostDB = try await second.engine(id: "primary").db
        let live = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing, database: hostDB, transport: transport)
        let sync = AgentControlPlaneReconciler(registry: second, client: live, hostDB: hostDB)
        transport.currentSnapshot = try snapshot(3, "Forbidden unsigned authority", unauthorized: true)
        let ignored = try await sync.reconcileSnapshot(try await live.fetchSnapshot())
        #expect(ignored.ignoredAgentIds == [id])
        try await assertLaunch()
        transport.currentSnapshot = try snapshot(3, "Forbidden pending", state: .pendingOwnerApproval)
        let pending = try await sync.reconcileSnapshot(try await live.fetchSnapshot())
        #expect(pending.pendingApprovalAgentIds == [id])
        try await assertLaunch()
        transport.currentSnapshot = try snapshot(4, "Removed", state: .removed)
        // Suspend openAttempt until the signed removal has completed on the same
        // registry. The routine retains its original engine throughout the await.
        let binding = WorkspaceEnrollmentBinding(origin: Self.origin, workspaceId: Self.workspaceA,
            appNpub: Self.appAmbulando, agentNpub: engine.identity.npub, trustedAuthors: [owner.npub])
        try engine.db.saveBinding(binding)
        let schema = RoutineExpectedData(mode: .fields,
            fields: [.init(key: "confidence", label: "Confidence", type: .percentage, required: true)],
            validate: true, repairAttempts: 1)
        let removal = try await live.fetchSnapshot()
        actor LaunchCount {
            var value = 0
            func next() -> Int { value += 1; return value }
        }
        for remove in [false, true] {
            let calls = LaunchCount()
            let run = UUID().uuidString.lowercased()
            let steps = StepDataServerFixture {
                if remove {
                    let removed = try await sync.reconcileSnapshot(removal)
                    #expect(removed.removedAgentIds == [id])
                    #expect(await second.record(controlPlaneAgentId: id) == nil)
                }
            }
            do {
                let result = try await engine.routineAgent("Extract", inputs: Data("{}".utf8), binding: binding,
                    stepKey: "score", occurrence: run, expectedData: schema, stepDataClient: steps,
                    cliStepRunner: { prompt, folders, _ in
                        let turn = await calls.next()
                        if turn == 2 {
                            #expect(folders.isEmpty)
                            #expect(!prompt.contains("New headless instructions"))
                        }
                        try await steps.writeConfidence(occurrence: run, step: "score", agent: binding.agentNpub, turn: turn)
                        return CLISDKRunOutput(status: "completed", text: "Answer", exitCode: 0)
                    })
                #expect(!remove)
                #expect(result.stepDataRef?.revision == 2)
            } catch let failure as RoutineStepFailure {
                #expect(remove)
                #expect(failure.repairAttempted)
                #expect(failure.stepDataRef?.revision == 1)
            }
            if remove {
                await #expect(throws: RoutineError.hostDisabled) {
                    _ = try await engine.routineAgent("Retained engine", inputs: Data("{}".utf8), binding: binding,
                        cliStepRunner: { _, _, _ in
                            _ = await calls.next()
                            return CLISDKRunOutput(status: "completed", text: "Unexpected", exitCode: 0)
                        })
                }
            }
            // Only the original turn may have launched after removal interrupts repair.
            #expect(await calls.value == (remove ? 1 : 2))
            let states = await steps.attemptStates(occurrence: run, stepKey: "score")
            #expect(states == ["failed", remove ? "failed" : "succeeded"])
        }
        #expect(await second.record(controlPlaneAgentId: id) == nil)
        await assertBlocked()
        await second.shutdownAll()
    }

    @MainActor
    @Test(arguments: ["old", "new", "unsupported", "account", "engine", "stale", "match"])
    func pairingRegistrationBoundary(_ scenario: String) async throws {
        let version = LocalAgentHostEngine.hostVersion
        let status = HostPairingStatus(hostVersion: scenario == "old" ? "1" : scenario == "new" ? "99" : version,
            supportsBoundPairing: scenario != "unsupported", saved: nil, running: false)
        let original = NSObject()
        var engine = original
        var account = "owner"
        var writes = 0
        do {
            try await status.registerIfCurrent(account: account, engine: original, current: {
                (account, engine, scenario != "stale")
            }, device: {
                await Task.yield()
                if scenario == "account" { account = "other" }
                if scenario == "engine" { engine = NSObject() }
                return "device"
            }) { key in
                #expect(key == "device")
                writes += 1
            }
            #expect(scenario == "match")
        } catch is LocalAgentError {
            #expect(scenario != "match")
        }
        #expect(writes == (scenario == "match" ? 1 : 0))
    }

    @Test func ipcControlPlanePairingPersistsOnlyOriginAndOwner() async throws {
        let root = try Self.makeTempDir("ac-ipc")
        let base = try Self.makeTempDir("ac-ipc-base")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: base)
        }
        let store = InMemorySecretStore()
        let registry = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        defer { Task { await registry.shutdownAll() } }

        let ownerNpub = try Self.keyPair(0x11).npub
        await #expect(throws: LocalAgentError.self) {
            try await registry.pairControlPlane(origin: Self.origin, ownerNpub: ownerNpub,
                deviceNpub: ownerNpub, startLoop: false)
        }
        #expect(try await registry.controlPlanePairing() == nil)
        let pairing = try await registry.pairControlPlane(origin: Self.origin, ownerNpub: ownerNpub, deviceNpub: try await registry.deviceNpub(), startLoop: false)
        #expect(pairing.origin == Self.origin)
        #expect(pairing.ownerNpub == ownerNpub)
        #expect(try await registry.controlPlanePairing()?.ownerNpub == ownerNpub)

        let key = try await registry.deviceNpub()
        await #expect(throws: LocalAgentError.self) {
            try await registry.pairControlPlane(origin: "https://other.test", ownerNpub: ownerNpub,
                deviceNpub: key, startLoop: false)
        }
        #expect(try await registry.controlPlanePairing()?.origin == Self.origin)
        try await registry.unpairControlPlane()
        let server = try HostControlServer(registry: registry, descriptorURL: root.appendingPathComponent("control.json"))
        let endpoint = try await server.start()
        let client = LocalAgentHostClient(descriptor: endpoint)
        defer { server.stop() }
        let origin = "http://127.0.0.1:1"
        #expect(try await client.controlPlanePairing() == nil)
        #expect(try await client.device().deviceNpub == key)
        await #expect(throws: LocalAgentError.self) {
            try await client.pairControlPlane(origin: origin, ownerNpub: ownerNpub, deviceNpub: ownerNpub)
        }
        #expect(try await client.controlPlanePairing() == nil)
        let preflight = try await client.pairingStatus()
        #expect(preflight.hostVersion == LocalAgentHostEngine.hostVersion)
        #expect(!preflight.running && preflight.saved == nil)
        for invalid in [HostPairingStatus(hostVersion: "", supportsBoundPairing: true, saved: nil, running: false),
                        HostPairingStatus(hostVersion: "1", supportsBoundPairing: false, saved: nil, running: false)] {
            #expect(throws: LocalAgentError.self) { try invalid.requireBoundPairing() }
        }
        // Cancel after dispatch. Persistence completes but startup fails.
        let interrupted = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await registry.pairControlPlane(origin: origin, ownerNpub: ownerNpub, deviceNpub: key)
        }
        await #expect(throws: CancellationError.self) { try await interrupted.value }
        let disconnected = LocalAgentHostClient(descriptor: .init(version: endpoint.version, port: endpoint.port,
            token: "invalid", pid: endpoint.pid, agentNpub: endpoint.agentNpub))
        await #expect(throws: LocalAgentError.self) {
            _ = try await disconnected.pairControlPlane(origin: origin, ownerNpub: ownerNpub, deviceNpub: key)
        }
        let partial = try await client.pairingStatus()
        #expect(partial.saved?.ownerNpub == ownerNpub && !partial.running)
        let before = await registry.records.map(\.id)
        for _ in 0..<2 {
            let saved = try await client.pairControlPlane(origin: origin, ownerNpub: ownerNpub, deviceNpub: key)
            #expect(saved.origin == origin && saved.ownerNpub == ownerNpub)
            #expect(try await client.pairingStatus().running)
            #expect(try await client.controlPlanePairing()?.ownerNpub == ownerNpub)
        }
        #expect(await registry.records.map(\.id) == before)
        try await client.unpairControlPlane()
        #expect(try await registry.controlPlanePairing() == nil)
    }

    @Test func headlessReconcilerFailsClosedOnTamperedResealExpiredDelegateAndRevokedDevice() async throws {
        let root = try Self.makeTempDir("ac-neg")
        let base = try Self.makeTempDir("ac-neg-base")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: base)
        }
        let store = InMemorySecretStore()
        let registry = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        defer { Task { await registry.shutdownAll() } }

        let deviceIdentity = try await registry.ensureDeviceIdentity()
        let owner = try Self.keyPair(0x31)
        let cos = try Self.keyPair(0x32)
        let key1 = SyncCipher.randomKey()

        let transport = MockHostControlTransport(ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, key: key1)
        let stateDB = try LocalAgentDatabase(path: root.appendingPathComponent("cp-neg-state.sqlite").path)
        let pairing = try AgentControlPairing(origin: Self.origin, ownerNpub: owner.npub)
        let client = AgentControlPlaneClient(
            deviceIdentity: deviceIdentity,
            pairing: pairing,
            database: stateDB,
            transport: transport
        )
        let reconciler = AgentControlPlaneReconciler(registry: registry, client: client, hostDB: stateDB)

        // 1. Expired delegate (`expires_at` in the past) MUST be rejected fail-closed.
        let expiredRule = AgentControlDelegateRule(
            npub: cos.npub,
            scopes: [.read, .configure, .createAgent],
            allowedDevices: ["*"],
            allowHostEscalation: true,
            expiresAt: "2020-01-01T00:00:00Z"
        )
        let expiredAgentId = "cccccccc-1111-4222-8333-444444444444"
        let desired = AgentControlDesiredPayload(agentId: expiredAgentId, name: "ExpiredCos", instructions: "Hello")
        let expiredRow = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, agentId: expiredAgentId,
            epoch: 1, rev: 1, key: key1, desired: desired, signer: cos, wireState: .active
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: deviceIdentity.npub, epoch: 1, policyRev: 1, key: key1,
            delegates: [expiredRule], agents: [expiredRow]
        )
        let outExpired = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(outExpired.ignoredAgentIds == [expiredAgentId])
        #expect(await registry.record(controlPlaneAgentId: expiredAgentId) == nil)

        // 2. Resealed agent missing `desired_origin_sig` MUST fail closed.
        let activeRule = AgentControlDelegateRule(
            npub: cos.npub,
            scopes: [.read, .configure, .createAgent],
            allowedDevices: ["*"],
            allowHostEscalation: false,
            expiresAt: nil
        )
        let missingOriginId = "dddddddd-1111-4222-8333-444444444444"
        let originRow = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, agentId: missingOriginId,
            epoch: 1, rev: 1, key: key1, desired: AgentControlDesiredPayload(agentId: missingOriginId, name: "Originless"),
            signer: cos, wireState: .pendingOwnerApproval
        )
        let missingOriginReseal = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: deviceIdentity.npub, agentId: missingOriginId,
            epoch: 2, rev: 2, key: key1, desired: AgentControlDesiredPayload(agentId: missingOriginId, name: "Originless"),
            signer: owner, wireState: .active,
            desiredMode: .reseal(state: .pendingOwnerApproval, originSignerNpub: cos.npub, originId: originRow.desiredSig.id),
            desiredSignerNpubOverride: cos.npub,
            desiredOriginSig: nil // <-- stripped!
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: deviceIdentity.npub, epoch: 2, policyRev: 2, key: key1,
            delegates: [activeRule], agents: [missingOriginReseal]
        )
        let outMissingOrigin = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(outMissingOrigin.ignoredAgentIds == [missingOriginId])
        #expect(await registry.record(controlPlaneAgentId: missingOriginId) == nil)

        // 3. Tampered extra tag on a kind 33362 proof MUST fail closed.
        let tamperedId = "eeeeeeee-1111-4222-8333-444444444444"
        let tamperedPayload = AgentControlDesiredPayload(agentId: tamperedId, name: "Tampered")
        let tamperedAAD = try AgentControlAAD(ownerNpub: owner.npub, epoch: 2, slot: .desired, subjectId: tamperedId, rev: 1)
        let tamperedEnc = try AgentControlCrypto.seal(try JSONEncoder().encode(tamperedPayload), key: key1, aad: tamperedAAD)
        let validSig = try AgentControlCrypto.signSlotProof(
            envelope: tamperedEnc, ownerNpub: owner.npub, slot: .desired, subjectId: tamperedId,
            rev: 1, deviceNpub: deviceIdentity.npub, desiredMode: .standard(state: .active), secretScalar: owner.secret
        )
        let extraTagTemplate = NostrEventTemplate(
            kind: AgentControlCrypto.proofKind,
            tags: validSig.tags + [["extra", "tamper"]],
            content: validSig.content,
            createdAt: validSig.created_at
        )
        let extraTagSigned = try NostrSerialization.sign(template: extraTagTemplate, secretScalar: owner.secret)
        let tamperedSig = AgentControlProofEvent(
            id: extraTagSigned.id, pubkey: extraTagSigned.pubkey, created_at: extraTagSigned.created_at,
            kind: extraTagSigned.kind, tags: extraTagSigned.tags, content: extraTagSigned.content, sig: extraTagSigned.sig
        )
        let tamperedRow = AgentControlAgentRecord(
            agentId: tamperedId, deviceNpub: deviceIdentity.npub, agentNpub: nil,
            state: .active, desiredEnc: tamperedEnc, desiredSig: tamperedSig,
            desiredSignerNpub: owner.npub, desiredResealedByNpub: nil, desiredOriginSig: nil,
            desiredRev: 1, reportedEnc: nil, reportedSig: nil, reportedRev: 0, reportedStale: false
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: deviceIdentity.npub, epoch: 2, policyRev: 2, key: key1,
            delegates: [activeRule], agents: [tamperedRow]
        )
        let outTampered = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(outTampered.ignoredAgentIds == [tamperedId])
        #expect(await registry.record(controlPlaneAgentId: tamperedId) == nil)

        // 4. Revoked device (`403 device_revoked` AND snapshot `revoked_at != nil`) fails closed cleanly.
        transport.forcedError = (403, "device_revoked")
        await #expect(throws: AgentControlHostError.accessRevoked(code: "device_revoked")) {
            _ = try await client.fetchSnapshot()
        }
        transport.forcedError = nil
        let revokedSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: deviceIdentity.npub, epoch: 2, policyRev: 2, key: key1,
            delegates: [activeRule], agents: []
        )
        let revokedDevice = AgentControlDeviceRecord(
            deviceNpub: deviceIdentity.npub, metaEnc: nil, metaSig: nil, metaRev: 1, stale: false, revokedAt: "2026-12-31T00:00:00Z"
        )
        transport.currentSnapshot = AgentControlSnapshot(
            ownerNpub: revokedSnapshot.ownerNpub, currentEpoch: revokedSnapshot.currentEpoch,
            policyRev: revokedSnapshot.policyRev,
            delegationPolicy: revokedSnapshot.delegationPolicy, delegationPolicySig: revokedSnapshot.delegationPolicySig,
            myKeyWrap: revokedSnapshot.myKeyWrap, devices: [revokedDevice], agents: [], cursor: revokedSnapshot.cursor
        )
        let denied = try #require(transport.currentSnapshot)
        let outcomeRevoked = try await reconciler.reconcileSnapshot(.init(snapshot: denied, epoch: 2, key: key1))
        #expect(outcomeRevoked.deviceRevoked == true)
    }

    // MARK: - 5. Explicit Local Agent Adoption (IPC + Reconciler + Reboot + Crash Recovery)

    @Test func adoptExistingLocalAgentPreservesIdentityBindingsAndFencesLegacyControl() async throws {
        let root = try Self.makeTempDir("ac-adopt")
        let base = try Self.makeTempDir("ac-adopt-base")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: base)
        }
        let store = InMemorySecretStore()
        let registry = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)

        let owner = try Self.keyPair(0x61)
        let otherIdentity = try Self.keyPair(0x62)
        let device = try await registry.ensureDeviceIdentity()
        let key = SyncCipher.randomKey()
        let transport = MockHostControlTransport(ownerNpub: owner.npub, deviceNpub: device.npub, key: key)

        // Create an existing local agent with an enabled workspace binding, folder grant, internet grant,
        // local-only provider flags, and a legacy RemoteAgentBinding.
        let created = try await registry.create(name: "Grug")
        let engine = try await registry.engine(id: created.id)
        let existingNpub = engine.identity.npub
        let existingHome = try #require(created.baseFolder)
        try "# Local Grug Instructions\nKeep it simple.".write(
            to: URL(fileURLWithPath: existingHome).appendingPathComponent("AGENTS.md"),
            atomically: true,
            encoding: .utf8
        )
        let fakeCLI = root.appendingPathComponent("agy")
        try "#!/bin/sh\necho ok\n".write(to: fakeCLI, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)
        let validatedCLIPath = canonicalFilesystemPath(fakeCLI.path)
        var provider = try engine.db.providerConfig().switching(to: .byoCLISDK)
        provider.cliKind = .antigravity
        provider.modelId = "gemini-4-neon-high"
        provider.unrestrictedLocalExecution = true
        provider.cliExecutablePath = validatedCLIPath
        try await engine.setProviderConfig(provider)
        _ = try await engine.setInternetPermission(.always)
        let binding = WorkspaceEnrollmentBinding(
            id: "ws-existing-1",
            origin: Self.origin,
            workspaceId: Self.workspaceA,
            appNpub: Self.appAmbulando,
            agentNpub: existingNpub,
            subscriptionId: "sub-preserve-me",
            trustedAuthors: [owner.npub],
            allowedApps: [Self.appAmbulando, Self.appAlexandria],
            enabled: true
        )
        try engine.db.saveBinding(binding)
        let legacyHome = try AgentHomeWorkspace(origin: Self.origin, workspaceId: Self.workspaceA, appNpub: Self.appAmbulando)
        _ = try await registry.adopt(agentId: created.id, definitionId: UUID().uuidString.lowercased(), home: legacyHome)
        #expect(await registry.record(id: created.id)?.remote != nil)

        // Pair host and start IPC server.
        let pairing = try await registry.pairControlPlane(
            origin: Self.origin,
            ownerNpub: owner.npub,
            deviceNpub: device.npub,
            startLoop: false
        )
        let server = try HostControlServer(registry: registry, descriptorURL: root.appendingPathComponent("adopt-control.json"))
        let endpoint = try await server.start()
        defer { server.stop() }
        let ipc = LocalAgentHostClient(descriptor: endpoint)

        // Unadopted summary reports nil controlPlaneAgentId.
        let beforeList = try await ipc.agents()
        #expect(beforeList.first(where: { $0.id == created.id })?.controlPlaneAgentId == nil)

        // 1. Prepare adoption draft over IPC: preserves workspaces, folders, provider, leaves instructions blank.
        let controlPlaneId = "12345678-1111-4222-8333-444444444444"
        let draft = try await ipc.prepareControlPlaneAdoption(localAgentId: created.id, controlPlaneAgentId: controlPlaneId)
        #expect(draft.localAgentId == created.id)
        #expect(draft.agentNpub == existingNpub)
        #expect(draft.deviceNpub == device.npub)
        #expect(draft.desired.agentId == controlPlaneId)
        #expect(draft.desired.name == "Grug")
        #expect(draft.desired.instructions.isEmpty)
        #expect(draft.desired.internetMode == "always")
        #expect(draft.desired.workspaces.count == 1)
        #expect(draft.desired.workspaces[0].workspaceId == Self.workspaceA)
        #expect(draft.desired.workspaces[0].allowedApps == [Self.appAmbulando, Self.appAlexandria])

        // 2. Simulate SSE race BEFORE local commit: NStack already has the new row with pinned agent_npub.
        // Reconciler MUST ignore it and MUST NOT mint a duplicate local agent!
        let db = try await registry.engine(id: "primary").db
        let cpClient = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing, database: db, transport: transport)
        let reconciler = AgentControlPlaneReconciler(registry: registry, client: cpClient, hostDB: db) { _, b in b }
        let row1 = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: device.npub, agentId: controlPlaneId,
            epoch: 1, rev: 1, key: key, desired: draft.desired, signer: owner, wireState: .active,
            agentNpub: existingNpub
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: device.npub, epoch: 1, policyRev: 1, key: key, delegates: [], agents: [row1]
        )
        let raceOutcome = try await reconciler.reconcileSnapshot(try await cpClient.fetchSnapshot())
        #expect(raceOutcome.ignoredAgentIds == [controlPlaneId])
        #expect(await registry.records.count == 2) // primary + Grug only; no duplicate spawned!

        // 3. Mismatched agent_npub MUST fail closed on commit.
        let badCommit = ControlPlaneAdoptionCommit(
            localAgentId: created.id,
            controlPlaneAgentId: controlPlaneId,
            origin: Self.origin,
            ownerNpub: owner.npub,
            deviceNpub: device.npub,
            agentNpub: otherIdentity.npub,
            desiredRev: 1,
            eventId: row1.desiredSig.id,
            desired: draft.desired
        )
        await #expect(throws: LocalAgentError.self) {
            _ = try await ipc.commitControlPlaneAdoption(badCommit)
        }
        #expect(await registry.record(id: created.id)?.controlPlaneAgentId == nil)

        // 4. Commit adoption over IPC: binds controlPlaneAgentId, clears legacy remote binding, seeds applied state.
        let validCommit = ControlPlaneAdoptionCommit(
            localAgentId: created.id,
            controlPlaneAgentId: controlPlaneId,
            origin: Self.origin,
            ownerNpub: owner.npub,
            deviceNpub: device.npub,
            agentNpub: existingNpub,
            desiredRev: 1,
            eventId: row1.desiredSig.id,
            desired: draft.desired
        )
        let adoptedSummary = try await ipc.commitControlPlaneAdoption(validCommit)
        #expect(adoptedSummary.id == created.id)
        #expect(adoptedSummary.agentNpub == existingNpub)
        #expect(adoptedSummary.controlPlaneAgentId == controlPlaneId)
        #expect(await registry.record(id: created.id)?.remote == nil)

        // Idempotent retry of commit succeeds cleanly.
        let retried = try await ipc.commitControlPlaneAdoption(validCommit)
        #expect(retried.controlPlaneAgentId == controlPlaneId)

        // Legacy mailbox mutation over /v1/management-profile is refused once adopted.
        let dummyEvent = try NostrSerialization.sign(
            template: NostrEventTemplate(kind: 1, tags: [], content: "{}"),
            secretScalar: owner.secret
        )
        let legacyCmd = ManagementCommand(workspace: Self.workspaceA, app: Self.appAmbulando,
                                          snapshotRevision: 1, editRevision: 1, event: dummyEvent, controls: true)
        await #expect(throws: LocalAgentError.self) {
            _ = try await ipc.scoped(to: created.id).management(legacyCmd)
        }

        // 5. Reconciler immediately publishes PUT /reported for rev 1 without wiping subscriptionId or AGENTS.md.
        let afterAdopt = try await reconciler.reconcileSnapshot(try await cpClient.fetchSnapshot())
        #expect(afterAdopt.republishedReportedAgentIds == [controlPlaneId])
        #expect(transport.publishedReports.last?.agentId == controlPlaneId)
        #expect(transport.publishedReports.last?.agentNpub == existingNpub)
        #expect(transport.publishedReports.last?.payload.appliedDesiredRev == 1)
        let preservedBinding = try #require(try engine.db.listBindings().first)
        #expect(preservedBinding.subscriptionId == "sub-preserve-me")
        #expect(preservedBinding.appNpub == Self.appAmbulando)
        let context1 = try await engine.sessionContext("Check", explicitWorkDir: nil, folders: [])
        #expect(context1.1.contains("Local Grug Instructions"))

        // 6. Mismatched agent_npub on NStack snapshot for this adopted agent MUST be rejected fail-closed!
        let spoofedRow = AgentControlAgentRecord(
            agentId: row1.agentId, deviceNpub: row1.deviceNpub, agentNpub: otherIdentity.npub,
            state: row1.state, desiredEnc: row1.desiredEnc, desiredSig: row1.desiredSig,
            desiredSignerNpub: row1.desiredSignerNpub, desiredResealedByNpub: row1.desiredResealedByNpub,
            desiredOriginSig: row1.desiredOriginSig, desiredRev: row1.desiredRev,
            reportedEnc: row1.reportedEnc, reportedSig: row1.reportedSig,
            reportedRev: row1.reportedRev, reportedStale: row1.reportedStale
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: device.npub, epoch: 1, policyRev: 1, key: key, delegates: [], agents: [spoofedRow]
        )
        let spoofOutcome = try await reconciler.reconcileSnapshot(try await cpClient.fetchSnapshot())
        #expect(spoofOutcome.ignoredAgentIds == [controlPlaneId])

        // 7. Subsequent owner edit (rev 2) updates the adopted agent in place while preserving identity & local-only flags.
        var desired2 = draft.desired
        desired2.instructions = "Extra remote note"
        desired2.modelId = "gemini-4-carbon-high"
        let row2 = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: device.npub, agentId: controlPlaneId,
            epoch: 1, rev: 2, key: key, desired: desired2, signer: owner, wireState: .active,
            agentNpub: existingNpub,
            reportedRev: 1, previousReport: transport.lastReport, reportedStale: false
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: device.npub, epoch: 1, policyRev: 1, key: key, delegates: [], agents: [row2]
        )
        let editOutcome = try await reconciler.reconcileSnapshot(try await cpClient.fetchSnapshot())
        #expect(editOutcome.appliedAgentIds == [controlPlaneId])
        #expect(try engine.db.providerConfig().modelId == "gemini-4-carbon-high")
        #expect(try engine.db.providerConfig().unrestrictedLocalExecution == true)
        #expect(try engine.db.providerConfig().cliExecutablePath == validatedCLIPath)
        #expect(try engine.db.listBindings().first?.subscriptionId == "sub-preserve-me")
        let context2 = try await engine.sessionContext("Check", explicitWorkDir: nil, folders: [])
        #expect(context2.1.contains("Extra remote note"))
        #expect(context2.1.contains("Local Grug Instructions"))
        await registry.shutdownAll()

        // 8. Reboot behavior: adopted agent starts quarantined & stopped, then resumes on first verified snapshot.
        let rebooted = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        try await rebooted.bootAll(installSystemObservers: false, sweepOrphans: false)
        defer { Task { await rebooted.shutdownAll() } }
        let rebootedEngine = try await rebooted.engine(id: created.id)
        #expect(rebootedEngine.identity.npub == existingNpub)
        #expect(try rebootedEngine.db.desiredState() == .stopped)
        let rebootDB = try await rebooted.engine(id: "primary").db
        let rebootClient = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing, database: rebootDB, transport: transport)
        let rebootReconciler = AgentControlPlaneReconciler(registry: rebooted, client: rebootClient, hostDB: rebootDB) { _, b in b }
        let row2AfterReport = AgentControlAgentRecord(
            agentId: row2.agentId, deviceNpub: row2.deviceNpub, agentNpub: existingNpub,
            state: row2.state, desiredEnc: row2.desiredEnc, desiredSig: row2.desiredSig,
            desiredSignerNpub: row2.desiredSignerNpub, desiredResealedByNpub: row2.desiredResealedByNpub,
            desiredOriginSig: row2.desiredOriginSig, desiredRev: row2.desiredRev,
            reportedEnc: transport.lastReport?.reportedEnc, reportedSig: transport.lastReport?.reportedSig,
            reportedRev: 2, reportedStale: false
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: device.npub, epoch: 1, policyRev: 1, key: key, delegates: [], agents: [row2AfterReport]
        )
        _ = try await rebootReconciler.reconcileSnapshot(try await rebootClient.fetchSnapshot())
        #expect(try rebootedEngine.db.desiredState() == .enabled)

        // 9. Removing an adopted agent with pinned agent_npub still republishes `state: .removed`
        //    on retry even after `localRecord` has been deleted and the first PUT /reported failed.
        if var b = try rebootedEngine.db.listBindings().first {
            b.subscriptionId = nil
            try rebootedEngine.db.saveBinding(b)
        }
        let removedRow = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: device.npub, agentId: controlPlaneId,
            epoch: 1, rev: 3, key: key, desired: desired2, signer: owner, wireState: .removed,
            agentNpub: existingNpub, desiredMode: .standard(state: .removed),
            reportedRev: 2, previousReport: transport.lastReport, reportedStale: false
        )
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: device.npub, epoch: 1, policyRev: 1, key: key, delegates: [], agents: [removedRow]
        )
        transport.failReports = true
        let failedRemoveOutcome = try await rebootReconciler.reconcileSnapshot(try await rebootClient.fetchSnapshot())
        #expect(failedRemoveOutcome.needsReportRetry == true)
        #expect(await rebooted.record(controlPlaneAgentId: controlPlaneId) == nil)

        transport.failReports = false
        let retriedRemoveOutcome = try await rebootReconciler.reconcileSnapshot(try await rebootClient.fetchSnapshot())
        #expect(retriedRemoveOutcome.removedAgentIds == [controlPlaneId])
        #expect(transport.publishedReports.last?.agentId == controlPlaneId)
        #expect(transport.publishedReports.last?.state == .removed)
        #expect(transport.publishedReports.last?.agentNpub == existingNpub)
    }

    @Test func adoptPrimaryRecoversWhenRemoteConfigDivergedBeforeLocalCommit() async throws {
        let root = try Self.makeTempDir("ac-adopt-diverge")
        let base = try Self.makeTempDir("ac-adopt-diverge-base")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: base)
        }
        let store = InMemorySecretStore()
        let registry = try LocalAgentRegistry(hostRoot: root, baseParent: base, secretStore: store)
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        defer { Task { await registry.shutdownAll() } }

        let owner = try Self.keyPair(0x71)
        let device = try await registry.ensureDeviceIdentity()
        let key = SyncCipher.randomKey()
        let transport = MockHostControlTransport(ownerNpub: owner.npub, deviceNpub: device.npub, key: key)
        let pairing = try await registry.pairControlPlane(
            origin: Self.origin,
            ownerNpub: owner.npub,
            deviceNpub: device.npub,
            startLoop: false
        )

        let primaryEngine = try await registry.engine(id: "primary")
        let primaryNpub = primaryEngine.identity.npub
        let controlPlaneId = "87654321-1111-4222-8333-444444444444"
        let draft = try await registry.prepareControlPlaneAdoption(localAgentId: "primary", controlPlaneAgentId: controlPlaneId)

        // Simulate crash after NStack createAgent + a remote owner edit to rev 2 before local commit runs.
        var remoteDesired = draft.desired
        remoteDesired.instructions = "Edited remotely before local bind"
        remoteDesired.desiredState = "stopped"
        let remoteRow = try Self.sealDesiredRow(
            ownerNpub: owner.npub, deviceNpub: device.npub, agentId: controlPlaneId,
            epoch: 1, rev: 2, key: key, desired: remoteDesired, signer: owner, wireState: .active,
            agentNpub: primaryNpub
        )

        let commit = ControlPlaneAdoptionCommit(
            localAgentId: "primary",
            controlPlaneAgentId: controlPlaneId,
            origin: Self.origin,
            ownerNpub: owner.npub,
            deviceNpub: device.npub,
            agentNpub: primaryNpub,
            desiredRev: 2,
            eventId: remoteRow.desiredSig.id,
            desired: remoteDesired
        )
        let summary = try await registry.commitControlPlaneAdoption(commit)
        #expect(summary.id == "primary")
        #expect(summary.controlPlaneAgentId == controlPlaneId)

        // Reconciler sees seeded appliedDesiredRev == 0 and applies verified rev 2 onto primary in place.
        let hostDB = primaryEngine.db
        let client = AgentControlPlaneClient(deviceIdentity: device, pairing: pairing, database: hostDB, transport: transport)
        let reconciler = AgentControlPlaneReconciler(registry: registry, client: client, hostDB: hostDB) { _, b in b }
        transport.currentSnapshot = try Self.makeSnapshot(
            owner: owner, deviceNpub: device.npub, epoch: 1, policyRev: 1, key: key, delegates: [], agents: [remoteRow]
        )
        let outcome = try await reconciler.reconcileSnapshot(try await client.fetchSnapshot())
        #expect(outcome.appliedAgentIds == [controlPlaneId])
        #expect(await registry.records.count == 1) // primary only; no duplicate!
        #expect(try primaryEngine.db.getSetting("control_plane_instructions") == "Edited remotely before local bind")
        #expect(try primaryEngine.db.desiredState() == .stopped)
        #expect(transport.publishedReports.last?.payload.appliedDesiredRev == 2)
        #expect(transport.publishedReports.last?.agentNpub == primaryNpub)
    }
}
