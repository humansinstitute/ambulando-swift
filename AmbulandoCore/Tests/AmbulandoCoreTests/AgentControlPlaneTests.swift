import Foundation
import P256K
import Testing
@testable import AmbulandoCore
@testable import AmbulandoSyncCrypto

/// Tests `AmbulandoCore.AgentControlPlane` (owner & delegate client, pairing, policy validation,
/// atomic Strengthened A rotation across repeated epochs, explicit approval, rollback defense, and SSE).
@Suite struct AgentControlPlaneTests {
    @MainActor private final class SwitchProbe: EventSigner, HTTPTransport {
        let signer: IdentityService
        let server = MockAgentControlServer()
        let switchAt: String
        var current = true
        var signatures = 0

        init(_ signer: IdentityService, at point: String) {
            self.signer = signer
            switchAt = point
        }

        func publicKeyHex() async throws -> String { try await signer.publicKeyHex() }

        func sign(_ template: NostrEventTemplate) async throws -> NostrEvent {
            let event = try await signer.sign(template)
            signatures += 1
            if switchAt == "sign\(signatures)" { current = false }
            return event
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let response = try await server.send(request)
            if switchAt == "response\(server.recordedRequests.count)" { current = false }
            return response
        }
    }

    @Test @MainActor func latePairingSwitch() async throws {
        let owner = try await Self.makeIdentity(secretByte: 11)
        let device = try await Self.makeIdentity(secretByte: 12)
        defer {
            try? FileManager.default.removeItem(at: owner.dir)
            try? FileManager.default.removeItem(at: device.dir)
        }
        let flow = ["GET", "POST", "GET", "PUT", "GET"]
        for (point, count) in [("sign1", 0), ("response1", 1), ("sign2", 1), ("response2", 2),
                               ("response3", 3), ("sign4", 3), ("response4", 4), ("response5", 5), ("success", 5)] {
            let origin = try TowerOrigin("https://\(UUID().uuidString).example.test")
            defer {
                UserDefaults.standard.removeObject(forKey: "agentControl.ownerProof.\(origin).\(owner.npub).\(device.npub)")
            }
            let probe = SwitchProbe(owner.service, at: point)
            let transport = PairingTransport(base: probe) {
                guard probe.current else { throw IdentityError.locked }
            }
            let client = TowerClient(origin: origin, transport: transport, signer: probe)
            func register() async throws {
                let plane = AgentControlPlane(client: client, identity: owner.service, signerNpub: owner.npub)
                _ = try await plane.pairDevice(deviceNpub: device.npub, metadata: .init(name: "Mac", hostVersion: "2"))
            }
            do {
                try await register()
                #expect(point == "success")
            } catch IdentityError.locked {
                #expect(!probe.current)
            }
            let captured = probe.server.recordedRequests.map(\.method)
            print(point, captured)
            #expect(captured == Array(flow.prefix(count)))
            probe.current = true
            try await register()
            #expect(probe.server.recordedRequests.map(\.method).filter { $0 != "GET" } == ["POST", "PUT"])
        }
    }

    private static func makeIdentity(secretByte: UInt8) async throws -> (service: IdentityService, npub: String, secret: Data, dir: URL) {
        let secret = Data(repeating: secretByte, count: 32)
        let nsec = Bech32.encode(hrp: "nsec", data: secret)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ac-id-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        final class MemVaultSecret: VaultSecretStore, @unchecked Sendable {
            private let lock = NSLock()
            private var data: Data?
            func read() throws -> Data? { lock.withLock { data } }
            func write(_ d: Data) throws { lock.withLock { data = d } }
        }
        let service = IdentityService(vaultURL: dir.appendingPathComponent("vault.json"), secrets: MemVaultSecret())
        _ = try await service.importIdentity(nsec: nsec, pin: "1234")
        let pubHex = try await service.publicKeyHex()
        let npub = try #require(AgentControlBech32.npub(publicKeyHex: pubHex))
        return (service, npub, secret, dir)
    }

    /// Minimal stateful in-memory NStack `/api/v5/agent-control` server double for Core client tests.
    private final class MockAgentControlServer: HTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        var missingCode = "account_not_initialized"
        var ownerNpub: String?
        var epoch: Int = 1
        var policyRev: Int64 = 0
        var policy: AgentControlDelegationPolicy?
        var policySig: AgentControlProofEvent?
        var keyWraps: [String: AgentControlKeyWrap] = [:]
        var devices: [String: AgentControlDeviceRecord] = [:]
        var agents: [String: AgentControlAgentRecord] = [:]
        var cursor: Int64 = 0
        var recordedRequests: [(method: String, path: String, body: Data?)] = []
        var invalidReportFor: String?
        var forceTamperStateOnGet: [String: AgentControlAgentState] = [:]

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            let method = (request.httpMethod ?? "GET").uppercased()
            let path = url.path
            let body = request.httpBody

            // Verify NIP-98 Authorization header and extract caller npub.
            let auth = try #require(request.value(forHTTPHeaderField: "Authorization"))
            #expect(auth.hasPrefix("Nostr "))
            let authPayload = try #require(Data(base64Encoded: String(auth.dropFirst(6))))
            let authEvent = try JSONDecoder().decode(NostrEvent.self, from: authPayload)
            #expect(SignatureVerifier.verify(authEvent))
            let callerNpub = try #require(AgentControlBech32.npub(publicKeyHex: authEvent.pubkey))

            return try lock.withLock {
                recordedRequests.append((method, path, body))
                func json(_ status: Int, _ obj: Any) throws -> (Data, HTTPURLResponse) {
                    let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
                    return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                func enc<T: Encodable>(_ status: Int, _ value: T) throws -> (Data, HTTPURLResponse) {
                    let data = try JSONEncoder().encode(value)
                    return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }

                if method == "POST", path == "/api/v5/agent-control/init" {
                    if ownerNpub != nil {
                        return try json(409, ["code": "already_initialized", "message": "already initialized"])
                    }
                    let req = try JSONDecoder().decode(AgentControlInitRequest.self, from: try #require(body))
                    ownerNpub = callerNpub
                    epoch = 1
                    policyRev = 1
                    policy = req.delegationPolicy
                    policySig = req.delegationPolicySig
                    keyWraps[callerNpub] = AgentControlKeyWrap(recipientNpub: callerNpub, epoch: 1, wrapperNpub: callerNpub, wrappedKey: req.wrappedKey)
                    return try json(201, ["ok": true, "current_epoch": 1, "policy_rev": 1, "cursor": cursor])
                }

                guard let owner = ownerNpub, let policy, let policySig else {
                    return try json(404, ["code": missingCode, "message": "not initialized"])
                }

                if method == "GET", path == "/api/v5/agent-control" {
                    let exposedAgents = agents.values.map { row -> AgentControlAgentRecord in
                        let corrupt = row.agentId == invalidReportFor
                        if let tampered = forceTamperStateOnGet[row.agentId] ?? (corrupt ? row.state : nil) {
                            return AgentControlAgentRecord(
                                agentId: row.agentId, deviceNpub: row.deviceNpub, agentNpub: corrupt ? owner : row.agentNpub,
                                state: tampered, desiredEnc: row.desiredEnc, desiredSig: row.desiredSig,
                                desiredSignerNpub: row.desiredSignerNpub, desiredResealedByNpub: row.desiredResealedByNpub,
                                desiredOriginSig: row.desiredOriginSig, desiredRev: row.desiredRev,
                                reportedEnc: corrupt ? row.desiredEnc : row.reportedEnc, reportedSig: corrupt ? row.desiredSig : row.reportedSig,
                                reportedRev: corrupt ? 1 : row.reportedRev, reportedStale: corrupt ? false : row.reportedStale
                            )
                        }
                        return row
                    }
                    let snap = AgentControlSnapshot(
                        ownerNpub: owner,
                        currentEpoch: epoch,
                        policyRev: policyRev,
                        delegationPolicy: policy,
                        delegationPolicySig: policySig,
                        myKeyWrap: keyWraps[callerNpub],
                        devices: Array(devices.values),
                        agents: exposedAgents,
                        cursor: String(cursor)
                    )
                    return try enc(200, snap)
                }

                if method == "PUT", path.hasPrefix("/api/v5/agent-control/devices/") {
                    let devNpub = String(path.dropFirst("/api/v5/agent-control/devices/".count))
                    let req = try JSONDecoder().decode(AgentControlUpsertDeviceRequest.self, from: try #require(body))
                    let existing = devices[devNpub]
                    guard (existing?.metaRev ?? 0) == req.expectedRev else {
                        return try json(409, ["code": "revision_conflict", "message": "meta_rev mismatch"])
                    }
                    if let wrapped = req.wrappedKey {
                        keyWraps[devNpub] = AgentControlKeyWrap(recipientNpub: devNpub, epoch: epoch, wrapperNpub: callerNpub, wrappedKey: wrapped)
                    }
                    devices[devNpub] = AgentControlDeviceRecord(
                        deviceNpub: devNpub, metaEnc: req.metaEnc, metaSig: req.metaSig,
                        metaRev: req.expectedRev + 1, stale: false, revokedAt: nil
                    )
                    cursor += 1
                    return try json(existing == nil ? 201 : 200, ["ok": true, "cursor": cursor])
                }

                if method == "PUT", path == "/api/v5/agent-control/policy" {
                    let req = try JSONDecoder().decode(AgentControlUpdatePolicyRequest.self, from: try #require(body))
                    guard req.expectedPolicyRev == policyRev else {
                        return try json(409, ["code": "revision_conflict", "message": "policy_rev mismatch"])
                    }
                    self.policy = req.delegationPolicy
                    self.policySig = req.delegationPolicySig
                    self.policyRev = req.delegationPolicy.policyRev
                    for wrap in req.keyWraps ?? [] {
                        if let rec = wrap.recipientNpub {
                            keyWraps[rec] = AgentControlKeyWrap(recipientNpub: rec, epoch: epoch, wrapperNpub: callerNpub, wrappedKey: wrap.wrappedKey)
                        }
                    }
                    cursor += 1
                    return try json(200, ["ok": true, "cursor": cursor])
                }

                if method == "POST", path == "/api/v5/agent-control/agents" {
                    let req = try JSONDecoder().decode(AgentControlCreateAgentRequest.self, from: try #require(body))
                    agents[req.agentId] = AgentControlAgentRecord(
                        agentId: req.agentId, deviceNpub: req.deviceNpub, agentNpub: req.agentNpub,
                        state: req.state ?? .active, desiredEnc: req.desiredEnc, desiredSig: req.desiredSig,
                        desiredSignerNpub: callerNpub, desiredResealedByNpub: nil, desiredOriginSig: nil,
                        desiredRev: 1, reportedEnc: nil, reportedSig: nil, reportedRev: 0, reportedStale: false
                    )
                    cursor += 1
                    return try json(201, ["ok": true, "cursor": cursor])
                }

                if method == "PUT", path.hasPrefix("/api/v5/agent-control/agents/"), path.hasSuffix("/desired") {
                    let mid = path.dropFirst("/api/v5/agent-control/agents/".count).dropLast("/desired".count)
                    let agentId = String(mid)
                    guard let existing = agents[agentId] else {
                        return try json(404, ["code": "agent_not_found", "message": "not found"])
                    }
                    let req = try JSONDecoder().decode(AgentControlPutDesiredRequest.self, from: try #require(body))
                    guard existing.desiredRev == req.expectedDesiredRev else {
                        return try json(409, ["code": "revision_conflict", "message": "desired_rev mismatch"])
                    }
                    let mode = try AgentControlCrypto.parseDesiredProofMode(from: req.desiredSig)
                    if existing.state == .pendingOwnerApproval && req.state == .active {
                        guard case .approve(let pid) = mode, pid == existing.desiredSig.id else {
                            return try json(422, ["code": "invalid_signature", "message": "explicit approve required"])
                        }
                    }
                    agents[agentId] = AgentControlAgentRecord(
                        agentId: agentId, deviceNpub: existing.deviceNpub, agentNpub: existing.agentNpub,
                        state: req.state ?? existing.state, desiredEnc: req.desiredEnc, desiredSig: req.desiredSig,
                        desiredSignerNpub: callerNpub, desiredResealedByNpub: nil, desiredOriginSig: nil,
                        desiredRev: existing.desiredRev + 1, reportedEnc: existing.reportedEnc,
                        reportedSig: existing.reportedSig, reportedRev: existing.reportedRev, reportedStale: existing.reportedStale
                    )
                    cursor += 1
                    return try json(200, ["ok": true, "cursor": cursor])
                }

                if method == "POST", path == "/api/v5/agent-control/rotate" {
                    let req = try JSONDecoder().decode(AgentControlRotateRequest.self, from: try #require(body))
                    guard req.expectedEpoch == epoch else {
                        return try json(409, ["code": "epoch_mismatch", "message": "epoch mismatch"])
                    }
                    let nextEpoch = epoch + 1
                    for dev in req.revokeDevices ?? [] {
                        if let existing = devices[dev] {
                            devices[dev] = AgentControlDeviceRecord(
                                deviceNpub: existing.deviceNpub, metaEnc: existing.metaEnc, metaSig: existing.metaSig,
                                metaRev: existing.metaRev, stale: true, revokedAt: "2026-12-31T04:00:00Z"
                            )
                        }
                    }
                    if let p = req.delegationPolicy, let ps = req.delegationPolicySig {
                        self.policy = p
                        self.policySig = ps
                        self.policyRev = p.policyRev
                    }
                    keyWraps.removeAll()
                    for wrap in req.keyWraps {
                        if let rec = wrap.recipientNpub {
                            keyWraps[rec] = AgentControlKeyWrap(recipientNpub: rec, epoch: nextEpoch, wrapperNpub: callerNpub, wrappedKey: wrap.wrappedKey)
                        }
                    }
                    let resealedDevicesByNpub = Dictionary(uniqueKeysWithValues: (req.devices ?? []).map { ($0.deviceNpub, $0) })
                    for (devNpub, existing) in devices where !existing.isRevoked {
                        if let updated = resealedDevicesByNpub[devNpub] {
                            devices[devNpub] = AgentControlDeviceRecord(
                                deviceNpub: devNpub, metaEnc: updated.metaEnc, metaSig: updated.metaSig,
                                metaRev: existing.metaRev + 1, stale: false, revokedAt: nil
                            )
                        } else {
                            devices[devNpub] = AgentControlDeviceRecord(
                                deviceNpub: devNpub, metaEnc: nil, metaSig: nil,
                                metaRev: existing.metaRev, stale: true, revokedAt: nil
                            )
                        }
                    }
                    for item in req.agents {
                        let existing = try #require(agents[item.agentId])
                        #expect(existing.desiredRev == item.expectedDesiredRev)
                        let originSig = existing.desiredOriginSig ?? existing.desiredSig
                        agents[item.agentId] = AgentControlAgentRecord(
                            agentId: existing.agentId, deviceNpub: existing.deviceNpub, agentNpub: existing.agentNpub,
                            state: existing.state, desiredEnc: item.desiredEnc, desiredSig: item.desiredSig,
                            desiredSignerNpub: existing.desiredSignerNpub, desiredResealedByNpub: callerNpub,
                            desiredOriginSig: originSig, desiredRev: existing.desiredRev + 1,
                            reportedEnc: nil, reportedSig: nil, reportedRev: existing.reportedRev, reportedStale: true
                        )
                    }
                    epoch = nextEpoch
                    cursor += 1
                    return try json(200, ["ok": true, "current_epoch": epoch, "cursor": cursor])
                }

                return try json(404, ["code": "not_found", "message": path])
            }
        }
    }

    @Test func fullLifecycleRepeatedRotationProvenanceAndApproval() async throws {
        let owner = try await Self.makeIdentity(secretByte: 0x11)
        let deviceA = try await Self.makeIdentity(secretByte: 0x22)
        let deviceB = try await Self.makeIdentity(secretByte: 0x33)
        let cos = try await Self.makeIdentity(secretByte: 0x44)
        let reader = try await Self.makeIdentity(secretByte: 0x55)

        defer {
            for identity in [owner, deviceA, deviceB, cos, reader] {
                try? FileManager.default.removeItem(at: identity.dir)
            }
        }
        let server = MockAgentControlServer()
        let origin = try TowerOrigin("https://\(UUID().uuidString).example.test")
        defer {
            for id in [deviceA.npub, deviceB.npub] {
                UserDefaults.standard.removeObject(forKey: "agentControl.ownerProof.\(origin).\(owner.npub).\(id)")
            }
        }
        let ownerClient = TowerClient(origin: origin, transport: server, signer: owner.service)
        let cosClient = TowerClient(origin: origin, transport: server, signer: cos.service)
        let ownerCP = AgentControlPlane(client: ownerClient, identity: owner.service, signerNpub: owner.npub)
        let cosCP = AgentControlPlane(client: cosClient, identity: cos.service, signerNpub: cos.npub)

        server.missingCode = "not_found"
        await #expect(throws: AgentControlClientError.self) {
            _ = try await ownerCP.pairDevice(deviceNpub: deviceA.npub, metadata: .init(name: "Mac", hostVersion: "2"))
        }
        #expect(server.recordedRequests.map(\.method) == ["GET"])
        server.missingCode = "account_not_initialized"

        // 1. Pair two devices (auto-initializes account at epoch 1).
        let snap1 = try await ownerCP.pairDevice(
            deviceNpub: deviceA.npub,
            metadata: AgentControlDeviceMetadata(name: "Mac Mini", hostVersion: "2.0.0")
        )
        let retry = try await ownerCP.pairDevice(deviceNpub: deviceA.npub,
            metadata: .init(name: "Retry", hostVersion: "2.0.1"))
        #expect(retry.devices == snap1.devices)
        #expect(snap1.currentEpoch == 1)
        #expect(snap1.devices.count == 1)
        #expect(snap1.devices[0].metadata?.name == "Mac Mini")

        _ = try await ownerCP.pairDevice(
            deviceNpub: deviceB.npub,
            metadata: AgentControlDeviceMetadata(name: "MacBook Pro", hostVersion: "2.0.0")
        )

        // 2. Add delegates via PUT /policy (non-removing).
        let cosRule = AgentControlDelegateRule(npub: cos.npub, scopes: [.read, .configure, .createAgent], allowedDevices: ["*"], allowHostEscalation: false)
        let readerRule = AgentControlDelegateRule(npub: reader.npub, scopes: [.read], allowedDevices: [deviceA.npub, deviceB.npub], allowHostEscalation: false)
        let snapPolicy = try await ownerCP.updatePolicy(nextDelegates: [readerRule, cosRule])
        #expect(snapPolicy.policyRev == 2)
        #expect(snapPolicy.delegationPolicy.delegates.count == 2)

        // Narrowing allowed_devices or removing a delegate via updatePolicy MUST fail locally with rotationRequired.
        await #expect(throws: AgentControlClientError.rotationRequired) {
            try await ownerCP.updatePolicy(nextDelegates: [cosRule])
        }
        let narrowedReader = AgentControlDelegateRule(npub: reader.npub, scopes: [.read], allowedDevices: [deviceA.npub], allowHostEscalation: false)
        await #expect(throws: AgentControlClientError.rotationRequired) {
            try await ownerCP.updatePolicy(nextDelegates: [cosRule, narrowedReader])
        }

        // 3. CoS creates a pending agent on deviceA.
        let pendingId = "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff"
        let pendingDesired = AgentControlDesiredPayload(
            agentId: pendingId,
            name: "Scout",
            instructions: "Monitor updates",
            internetMode: "always"
        )
        try await cosCP.createAgent(
            agentId: pendingId,
            deviceNpub: deviceA.npub,
            desired: pendingDesired,
            state: .pendingOwnerApproval,
            ownerNpub: owner.npub
        )
        let beforeRot = try await ownerCP.fetchSnapshot()
        let pendingBefore = try #require(beforeRot.agents.first { $0.record.agentId == pendingId })
        let matches = AgentControlViewRules.visibleAgents(in: beforeRot, deviceNpub: deviceA.npub,
            filter: .all, query: "scout", localDeviceNpub: deviceB.npub, currentWorkspaceId: nil, memberKeys: [])
        #expect(matches.map { $0.record.agentId } == [pendingId])
        #expect(AgentControlViewRules.visibleAgents(in: beforeRot, deviceNpub: deviceA.npub,
            filter: .thisDevice, query: "", localDeviceNpub: deviceB.npub, currentWorkspaceId: nil, memberKeys: []).isEmpty)
        func pairing(_ snapshot: AgentControlDecryptedSnapshot?, _ running: Bool?, _ account: String, key: String? = deviceB.npub) -> MacPairingStatusKind {
            .resolve(currentOrigin: "https://example.org", currentOwnerNpub: owner.npub, localDeviceNpub: key,
                     helperConnected: true, savedOrigin: "https://example.org", savedOwnerNpub: account,
                     syncRunning: running, snapshot: snapshot)
        }
        #expect(pairing(beforeRot, true, owner.npub) == .pairedAndSyncing)
        #expect(pairing(beforeRot, false, owner.npub) == .pairedSyncStopped)
        #expect(pairing(beforeRot, nil, owner.npub) == .verifiedSyncUnknown)
        #expect(pairing(beforeRot, true, reader.npub) == .pairedDifferentAccount(origin: "https://example.org"))
        let failed = AgentControlDecryptedSnapshot(ownerNpub: owner.npub, currentEpoch: beforeRot.currentEpoch,
            policyRev: beforeRot.policyRev, delegationPolicy: beforeRot.delegationPolicy, devices: [],
            agents: [], cursor: beforeRot.cursor, verificationFailures: [.init(slot: .device, subjectId: deviceB.npub, reason: "invalid")])
        let host = try #require(beforeRot.devices.first { $0.record.deviceNpub == deviceB.npub })
        func snapshotWith(_ devices: [AgentControlDecryptedDevice]) -> AgentControlDecryptedSnapshot {
            .init(ownerNpub: owner.npub, currentEpoch: beforeRot.currentEpoch, policyRev: beforeRot.policyRev,
                  delegationPolicy: beforeRot.delegationPolicy, devices: devices, agents: [], cursor: beforeRot.cursor)
        }
        let noMetadata = snapshotWith([.init(record: host.record, metadata: nil, metadataPlaintext: nil, verifiedSignerNpub: nil)])
        for running in [true, false] {
            for state in [pairing(nil, running, owner.npub), pairing(failed, running, owner.npub),
                          pairing(noMetadata, running, owner.npub), pairing(beforeRot, running, owner.npub, key: nil)] {
                #expect(state == .savedUnknown(running: running))
                #expect(state.actionTitle == nil)
                #expect(state.statusLabel?.contains("Server status unavailable") == true)
            }
        }
        let missing = pairing(snapshotWith([]), false, owner.npub)
        #expect(missing == .pairedNotFoundOnServer)
        #expect(missing.actionTitle == "Re-pair this Mac")
        #expect(pairing(failed, true, owner.npub).actionTitle == nil)
        #expect(AgentControlViewRules.visibleAgents(in: beforeRot, deviceNpub: deviceB.npub,
            filter: .all, query: "scout", localDeviceNpub: deviceB.npub, currentWorkspaceId: nil, memberKeys: []).isEmpty)
        server.invalidReportFor = pendingId
        let partial = try await ownerCP.fetchSnapshot()
        server.invalidReportFor = nil
        let retained = try #require(partial.agents.first { $0.record.agentId == pendingId })
        #expect(retained.desired == pendingBefore.desired)
        #expect(retained.reported == nil)
        #expect(partial.verificationFailures.contains { $0.slot == .reported && $0.subjectId == pendingId })
        #expect(AgentControlViewRules.activeAgentKeys(in: partial).isEmpty)
        #expect(AgentControlViewRules.visibleAgents(in: partial, deviceNpub: deviceA.npub,
            filter: .all, query: owner.npub, localDeviceNpub: nil, currentWorkspaceId: nil, memberKeys: []).isEmpty)
        let originalEventId = pendingBefore.record.desiredSig.id
        #expect(pendingBefore.originSignerNpub == cos.npub)
        #expect(pendingBefore.originEventId == originalEventId)
        #expect(pendingBefore.effectiveState == .pendingOwnerApproval)

        // 4. Rotate epoch 1 -> 2 (revoke reader & deviceB, omit devices array so surviving deviceA goes stale).
        let snapEpoch2 = try await ownerCP.rotate(revokeDevices: [deviceB.npub], nextDelegates: [cosRule], resealDevices: false)
        let stale = pairing(snapEpoch2, false, owner.npub, key: deviceA.npub)
        #expect(stale == .savedUnknown(running: false))
        #expect(stale.actionTitle == nil)
        let revoked = pairing(snapEpoch2, true, owner.npub)
        #expect(revoked == .pairedRevokedOnServer)
        #expect(revoked.actionTitle == nil)
        let activeDevices = Set(AgentControlViewRules.activeDevices(in: snapEpoch2).map { $0.record.deviceNpub })
        #expect(AgentControlViewRules.replacesLegacy(state: .active, device: deviceA.npub, activeDevices: activeDevices))
        #expect(!AgentControlViewRules.replacesLegacy(state: .removed, device: deviceA.npub, activeDevices: activeDevices))
        #expect(!AgentControlViewRules.replacesLegacy(state: .active, device: deviceB.npub, activeDevices: activeDevices))
        for key in [deviceA.npub, deviceB.npub] {
            await #expect(throws: AgentControlClientError.accessRevoked) {
                _ = try await ownerCP.pairDevice(deviceNpub: key, metadata: .init(name: "Retry", hostVersion: "2"))
            }
        }
        #expect(snapEpoch2.currentEpoch == 2)
        #expect(snapEpoch2.policyRev == 3)
        #expect(snapEpoch2.devices.first(where: { $0.record.deviceNpub == deviceA.npub })?.record.isStale == true)
        let pendingEpoch2 = try #require(snapEpoch2.agents.first { $0.record.agentId == pendingId })
        #expect(pendingEpoch2.record.desiredRev == 2)
        #expect(pendingEpoch2.originSignerNpub == cos.npub)
        #expect(pendingEpoch2.originEventId == originalEventId)
        #expect(pendingEpoch2.effectiveState == .pendingOwnerApproval)
        #expect(pendingEpoch2.desiredPlaintext == pendingBefore.desiredPlaintext)

        // Device unwraps the owner's new key and signs a fresh metadata slot.
        let wrap = try #require(server.keyWraps[deviceA.npub])
        let peer = try #require(AgentControlBech32.publicKeyHex(npub: owner.npub))
        let me = try #require(AgentControlBech32.publicKeyHex(npub: deviceA.npub))
        let plain = try await deviceA.service.nip44(.decrypt(peer: peer, payload: wrap.wrappedKey), expectedPublicKey: me)
        let key = try AgentControlCrypto.parseWrapKeyPlaintext(plain, expectedOwnerNpub: owner.npub, expectedEpoch: 2)
        let meta = AgentControlDeviceMetadata(name: "Resealed", hostVersion: "2")
        let aad = try AgentControlAAD(ownerNpub: owner.npub, epoch: 2, slot: .device, subjectId: deviceA.npub, rev: 2)
        let enc = try AgentControlCrypto.seal(JSONEncoder().encode(meta), key: key, aad: aad)
        let proof = try AgentControlCrypto.signSlotProof(envelope: enc, ownerNpub: owner.npub, slot: .device,
            subjectId: deviceA.npub, rev: 2, secretScalar: deviceA.secret)
        server.devices[deviceA.npub] = AgentControlDeviceRecord(deviceNpub: deviceA.npub, metaEnc: enc,
            metaSig: proof, metaRev: 2, stale: false, revokedAt: nil)
        let restarted = AgentControlPlane(client: ownerClient, identity: owner.service, signerNpub: owner.npub)
        let count = server.recordedRequests.count
        let reused = try await restarted.pairDevice(deviceNpub: deviceA.npub, metadata: meta)
        #expect(reused.devices.first { $0.record.deviceNpub == deviceA.npub }?.verifiedSignerNpub == deviceA.npub)
        #expect(server.recordedRequests.dropFirst(count).map(\.method) == ["GET"])
        let valid = try #require(server.devices[deviceA.npub])
        server.devices["duplicate"] = valid
        await #expect(throws: AgentControlClientError.accessRevoked) {
            _ = try await restarted.pairDevice(deviceNpub: deviceA.npub, metadata: meta)
        }
        server.devices["duplicate"] = nil
        for row in [
            AgentControlDeviceRecord(deviceNpub: deviceA.npub, metaEnc: enc, metaSig: nil, metaRev: 2),
            AgentControlDeviceRecord(deviceNpub: deviceA.npub, metaEnc: enc, metaSig: proof, metaRev: 3),
            AgentControlDeviceRecord(deviceNpub: deviceA.npub, metaEnc: enc, metaSig: proof, metaRev: 2, revokedAt: "2026-12-31T04:00:00Z")
        ] {
            server.devices[deviceA.npub] = row
            await #expect(throws: AgentControlClientError.accessRevoked) {
                _ = try await restarted.pairDevice(deviceNpub: deviceA.npub, metadata: meta)
            }
        }
        server.devices[deviceA.npub] = valid
        UserDefaults.standard.removeObject(forKey: "agentControl.ownerProof.\(origin).\(owner.npub).\(deviceA.npub)")
        await #expect(throws: AgentControlClientError.accessRevoked) {
            _ = try await restarted.pairDevice(deviceNpub: deviceA.npub, metadata: meta)
        }

        // 5. Repeated rotation epoch 2 -> 3 preserves ORIGINAL origin_id & pending state even if server strips state!
        let snapEpoch3 = try await ownerCP.rotate(resealDevices: false)
        #expect(snapEpoch3.currentEpoch == 3)
        server.forceTamperStateOnGet[pendingId] = .active
        let tamperedRead = try await ownerCP.fetchSnapshot()
        let pendingTampered = try #require(tamperedRead.agents.first { $0.record.agentId == pendingId })
        // Signed reseal tag says pending_owner_approval -> client MUST NOT trust server stripping state!
        #expect(pendingTampered.effectiveState == .pendingOwnerApproval)
        #expect(pendingTampered.originEventId == originalEventId)
        server.forceTamperStateOnGet.removeAll()

        // 6. Explicit owner approval with exact epoch 3 proposal_id transitions to active.
        let epoch3ProposalId = pendingTampered.record.desiredSig.id
        await #expect(throws: (any Error).self) {
            try await ownerCP.approvePendingAgent(agentId: pendingId, deviceNpub: deviceA.npub,
                expectedDesiredRev: pendingTampered.record.desiredRev, proposalId: epoch3ProposalId,
                approvedDesired: pendingTampered.desired, rawApprovedPlaintext: Data("{}".utf8))
        }
        await #expect(throws: AgentControlClientError.rejectionUnsupported) {
            try await ownerCP.revertPendingAgent(agentId: pendingId, deviceNpub: deviceA.npub,
                expectedDesiredRev: pendingTampered.record.desiredRev, proposalId: epoch3ProposalId,
                priorDesired: pendingTampered.desired)
        }
        #expect(try await ownerCP.fetchSnapshot().agents.first { $0.record.agentId == pendingId }?.record.desiredSig.id == epoch3ProposalId)
        try await ownerCP.approvePendingAgent(
            agentId: pendingId,
            deviceNpub: deviceA.npub,
            expectedDesiredRev: pendingTampered.record.desiredRev,
            proposalId: epoch3ProposalId,
            approvedDesired: pendingTampered.desired,
            rawApprovedPlaintext: pendingTampered.desiredPlaintext
        )
        let afterApprove = try await ownerCP.fetchSnapshot()
        let approved = try #require(afterApprove.agents.first { $0.record.agentId == pendingId })
        #expect(approved.effectiveState == .active)
        #expect(approved.record.desiredRev == 4)
        #expect(approved.desiredProofMode == .approve(proposalId: epoch3ProposalId))

        // 7. Rollback of current_epoch or policy_rev is rejected.
        server.epoch = 2
        await #expect(throws: AgentControlCryptoError.rollbackDetected(field: "current_epoch", incoming: 2, floor: 3)) {
            try await ownerCP.fetchSnapshot()
        }
    }

    @Test func sseStreamParsesNamedFramesAndCursorExpiry() async throws {
        let owner = try await Self.makeIdentity(secretByte: 0x11)
        let origin = try TowerOrigin("https://nstack.example.test")
        let client = TowerClient(origin: origin, transport: MockAgentControlServer(), signer: owner.service)
        let cp = AgentControlPlane(client: client, identity: owner.service, signerNpub: owner.npub)

        final class MockSSETransport: EventStreamTransport, @unchecked Sendable {
            let status: Int
            let chunks: [Data]
            init(status: Int = 200, chunks: [Data]) { self.status = status; self.chunks = chunks }
            func open(_ request: URLRequest) async throws -> (HTTPURLResponse, EventChunks) {
                let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    for c in chunks { cont.yield(c) }
                    cont.finish()
                }
                return (http, EventChunks(stream))
            }
        }

        let wire = """
        event: ready
        data: {"cursor":7,"session_expires_at":"2026-12-31T04:10:00Z"}

        : ping

        event: event
        id: 8
        data: {"cursor":8,"event_type":"epoch_rotated"}

        event: error
        data: {"code":"access_revoked"}

        """ + "\n"
        let stream = try await cp.openStream(cursor: "7", transport: MockSSETransport(chunks: [Data(wire.utf8)]))
        var received: [AgentControlStreamEvent] = []
        for try await ev in stream { received.append(ev) }
        #expect(received == [
            .ready(cursor: "7", sessionExpiresAt: "2026-12-31T04:10:00Z"),
            .event(AgentControlStreamNotice(cursor: 8, eventType: .epochRotated)),
            .terminalError(code: "access_revoked"),
        ])

        // 410 cursor_expired maps to explicit .cursorExpired.
        await #expect(throws: AgentControlClientError.cursorExpired) {
            _ = try await cp.openStream(
                cursor: "1",
                transport: MockSSETransport(status: 410, chunks: [Data(#"{"code":"cursor_expired"}"#.utf8)])
            )
        }
    }
}
