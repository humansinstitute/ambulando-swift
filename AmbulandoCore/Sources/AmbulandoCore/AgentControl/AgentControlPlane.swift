import AmbulandoSyncCrypto
import Foundation

/// Explicit failures from `AgentControlPlane` (never downgrades or skips signature verification).
public enum AgentControlClientError: LocalizedError, Equatable, Sendable {
    case rejectionUnsupported
    case signerRequired
    case keyUnavailable(epoch: Int)
    case missingPolicySignature
    case rotationRequired
    case alreadyInitialized
    case accountNotInitialized
    case cursorExpired
    case accessRevoked
    case delegateScopeDenied(String?)
    case revisionConflict(String?)
    case epochMismatch(String?)
    case http(status: Int, code: String?, message: String?)
    case malformedResponse(String)

    public var errorDescription: String? {
        switch self {
        case .rejectionUnsupported: "Signed rejection is unavailable. The proposal remains pending and current restrictions stay in effect."
        case .signerRequired: "An unlocked direct Nostr identity is required for agent control."
        case .keyUnavailable(let epoch): "The agent control-plane key for epoch \(epoch) is unavailable for this identity."
        case .missingPolicySignature: "The server returned a delegation policy without an owner signature."
        case .rotationRequired: "Removing a delegate, narrowing allowed devices, or immediately expiring a delegate requires atomic epoch rotation."
        case .alreadyInitialized: "The agent control plane is already initialized for this account."
        case .accountNotInitialized: "The agent control plane is not initialized for this account yet."
        case .cursorExpired: "The control-plane event stream cursor expired; re-snapshot required."
        case .accessRevoked: "Control-plane access was revoked."
        case .delegateScopeDenied(let detail): "Delegate scope denied" + (detail.map { ": \($0)" } ?? ".")
        case .revisionConflict(let detail): "Revision conflict" + (detail.map { ": \($0)" } ?? ".")
        case .epochMismatch(let detail): "Epoch mismatch" + (detail.map { ": \($0)" } ?? ".")
        case .http(let status, let code, let message):
            "Agent control HTTP \(status)" + (code.map { " (\($0))" } ?? "") + (message.map { ": \($0)" } ?? "")
        case .malformedResponse(let detail): "Malformed agent control response: \(detail)"
        }
    }
}

/// Verified, decrypted snapshot of an owner's account-level agent control plane.
public struct AgentControlDecryptedSnapshot: Sendable, Equatable {
    public struct VerificationFailure: Sendable, Equatable {
        public let slot: AgentControlSlot
        public let subjectId: String
        public let reason: String

        public init(slot: AgentControlSlot, subjectId: String, reason: String) {
            self.slot = slot
            self.subjectId = subjectId
            self.reason = reason
        }
    }

    public let ownerNpub: String
    public let currentEpoch: Int
    public let policyRev: Int64
    public let delegationPolicy: AgentControlDelegationPolicy
    public let devices: [AgentControlDecryptedDevice]
    public let agents: [AgentControlDecryptedAgent]
    public let cursor: String
    public let verificationFailures: [VerificationFailure]

    public init(
        ownerNpub: String,
        currentEpoch: Int,
        policyRev: Int64,
        delegationPolicy: AgentControlDelegationPolicy,
        devices: [AgentControlDecryptedDevice],
        agents: [AgentControlDecryptedAgent],
        cursor: String,
        verificationFailures: [VerificationFailure] = []
    ) {
        self.ownerNpub = ownerNpub
        self.currentEpoch = currentEpoch
        self.policyRev = policyRev
        self.delegationPolicy = delegationPolicy
        self.devices = devices
        self.agents = agents
        self.cursor = cursor
        self.verificationFailures = verificationFailures
    }
}

/// Shared Mac & iPhone client for NStack Encrypted Agent Control Plane (`/api/v5/agent-control`,
/// contract `agent-control-plane-v1` + Strengthened A amendment).
public actor AgentControlPlane {
    public static let basePath = "/api/v5/agent-control"

    private let client: TowerClient
    private let identity: IdentityService
    public let signerNpub: String

    private var cachedKeys: [String: (epoch: Int, key: Data)] = [:]
    private var epochFloors: [String: Int] = [:]
    private var policyRevFloors: [String: Int64] = [:]

    public init(client: TowerClient, identity: IdentityService, signerNpub: String) {
        self.client = client
        self.identity = identity
        self.signerNpub = signerNpub
    }

    public func setFloors(ownerNpub: String, epochFloor: Int, policyRevFloor: Int64) {
        epochFloors[ownerNpub] = max(epochFloors[ownerNpub] ?? 0, epochFloor)
        policyRevFloors[ownerNpub] = max(policyRevFloors[ownerNpub] ?? 0, policyRevFloor)
    }

    public func clearCachedKeys() {
        for key in Array(cachedKeys.keys) {
            if var entry = cachedKeys.removeValue(forKey: key) {
                entry.key.resetBytes(in: 0..<entry.key.count)
            }
        }
    }

    // MARK: - Snapshot & Decryption

    /// Fetches `GET /api/v5/agent-control`, verifies the owner-signed delegation policy, enforces monotonic
    /// `epoch` and `policy_rev` floors, unwraps `K(epoch)`, and verifies + decrypts all visible devices and agents
    /// including Strengthened A rotation provenance.
    public func fetchSnapshot(ownerNpub: String? = nil, now: Date = Date()) async throws -> AgentControlDecryptedSnapshot {
        try await identity.requireSigner(npub: signerNpub)
        let targetOwner = ownerNpub ?? signerNpub
        guard AgentControlBech32.isValidLowercaseNpub(targetOwner) else {
            throw AgentControlCryptoError.invalidNpub("owner_npub")
        }
        var query: [URLQueryItem] = []
        if let ownerNpub, ownerNpub != signerNpub {
            query.append(URLQueryItem(name: "owner", value: ownerNpub))
        }
        let data = try await sendJSON(method: "GET", path: Self.basePath, query: query, body: nil)
        let snapshot: AgentControlSnapshot
        do {
            snapshot = try JSONDecoder().decode(AgentControlSnapshot.self, from: data)
        } catch {
            throw AgentControlClientError.malformedResponse("snapshot decode failed")
        }
        guard snapshot.ownerNpub == targetOwner else {
            throw AgentControlClientError.malformedResponse("snapshot owner_npub mismatch")
        }

        if let floor = epochFloors[targetOwner], snapshot.currentEpoch < floor {
            throw AgentControlCryptoError.rollbackDetected(
                field: "current_epoch",
                incoming: Int64(snapshot.currentEpoch),
                floor: Int64(floor)
            )
        }
        if let floor = policyRevFloors[targetOwner], snapshot.policyRev < floor {
            throw AgentControlCryptoError.rollbackDetected(
                field: "policy_rev",
                incoming: snapshot.policyRev,
                floor: floor
            )
        }

        guard let policySig = snapshot.delegationPolicySig else {
            throw AgentControlClientError.missingPolicySignature
        }
        guard snapshot.delegationPolicy.policyRev == snapshot.policyRev else {
            throw AgentControlCryptoError.invalidPolicy("policy_rev mismatch between snapshot and delegation_policy")
        }
        try AgentControlCrypto.verifyPolicyProof(policySig, policy: snapshot.delegationPolicy, expectedOwnerNpub: targetOwner)

        epochFloors[targetOwner] = max(epochFloors[targetOwner] ?? 0, snapshot.currentEpoch)
        policyRevFloors[targetOwner] = max(policyRevFloors[targetOwner] ?? 0, snapshot.policyRev)

        let key = try await resolveKey(snapshot: snapshot, ownerNpub: targetOwner)

        var decryptedDevices: [AgentControlDecryptedDevice] = []
        var decryptedAgents: [AgentControlDecryptedAgent] = []
        var failures: [AgentControlDecryptedSnapshot.VerificationFailure] = []

        for device in snapshot.devices {
            if device.isStale {
                decryptedDevices.append(AgentControlDecryptedDevice(record: device, metadata: nil, metadataPlaintext: nil, verifiedSignerNpub: nil))
                continue
            }
            guard let metaEnc = device.metaEnc, let metaSig = device.metaSig else {
                decryptedDevices.append(AgentControlDecryptedDevice(record: device, metadata: nil, metadataPlaintext: nil, verifiedSignerNpub: nil))
                continue
            }
            do {
                let signer = try AgentControlCrypto.verifySlotProof(
                    metaSig,
                    envelope: metaEnc,
                    ownerNpub: targetOwner,
                    slot: .device,
                    subjectId: device.deviceNpub,
                    epoch: metaEnc.epoch,
                    rev: device.metaRev
                )
                guard signer == targetOwner || signer == device.deviceNpub else {
                    throw AgentControlCryptoError.invalidSignature("device metadata signer must be owner or device")
                }
                guard metaEnc.epoch == snapshot.currentEpoch else {
                    throw AgentControlCryptoError.invalidEpoch(metaEnc.epoch)
                }
                let aad = try AgentControlAAD(
                    ownerNpub: targetOwner,
                    epoch: metaEnc.epoch,
                    slot: .device,
                    subjectId: device.deviceNpub,
                    rev: device.metaRev
                )
                let plain = try AgentControlCrypto.open(metaEnc, key: key, aad: aad)
                let meta = try JSONDecoder().decode(AgentControlDeviceMetadata.self, from: plain)
                decryptedDevices.append(AgentControlDecryptedDevice(
                    record: device,
                    metadata: meta,
                    metadataPlaintext: plain,
                    verifiedSignerNpub: signer
                ))
            } catch {
                failures.append(.init(slot: .device, subjectId: device.deviceNpub, reason: error.localizedDescription))
            }
        }

        for agent in snapshot.agents {
            do {
                guard agent.desiredEnc.epoch == snapshot.currentEpoch else {
                    throw AgentControlCryptoError.invalidEpoch(agent.desiredEnc.epoch)
                }
                let mode = try AgentControlCrypto.parseDesiredProofMode(from: agent.desiredSig)
                let verifiedDesiredSigner: String
                let originSigner: String
                let originId: String
                let effectiveState: AgentControlAgentState

                switch mode {
                case .standard(let tagState):
                    if agent.state == .removed {
                        guard tagState == .removed else {
                            throw AgentControlCryptoError.invalidSignature("removed desired requires state=removed tag")
                        }
                    } else if tagState == .removed {
                        throw AgentControlCryptoError.invalidSignature("state=removed tag mismatch with non-removed row")
                    }
                    verifiedDesiredSigner = try AgentControlCrypto.verifySlotProof(
                        agent.desiredSig,
                        envelope: agent.desiredEnc,
                        ownerNpub: targetOwner,
                        slot: .desired,
                        subjectId: agent.agentId,
                        epoch: agent.desiredEnc.epoch,
                        rev: agent.desiredRev,
                        deviceNpub: agent.deviceNpub,
                        desiredMode: mode,
                        expectedSignerNpub: agent.desiredSignerNpub
                    )
                    guard isAuthorizedDesiredSigner(
                        verifiedDesiredSigner,
                        ownerNpub: targetOwner,
                        deviceNpub: agent.deviceNpub,
                        policy: snapshot.delegationPolicy,
                        now: now
                    ) else {
                        throw AgentControlCryptoError.invalidSignature("unauthorized desired signer")
                    }
                    originSigner = verifiedDesiredSigner
                    originId = agent.desiredSig.id
                    effectiveState = agent.state

                case .reseal(let resealState, let tagOriginSigner, let tagOriginId):
                    verifiedDesiredSigner = try AgentControlCrypto.verifySlotProof(
                        agent.desiredSig,
                        envelope: agent.desiredEnc,
                        ownerNpub: targetOwner,
                        slot: .desired,
                        subjectId: agent.agentId,
                        epoch: agent.desiredEnc.epoch,
                        rev: agent.desiredRev,
                        deviceNpub: agent.deviceNpub,
                        desiredMode: mode,
                        expectedSignerNpub: targetOwner
                    )
                    guard tagOriginSigner == agent.desiredSignerNpub else {
                        throw AgentControlCryptoError.invalidSignature("reseal origin_signer disagrees with desired_signer_npub")
                    }
                    if let originSig = agent.desiredOriginSig {
                        try AgentControlCrypto.verifyOriginDesiredProof(
                            originSig,
                            ownerNpub: targetOwner,
                            agentId: agent.agentId,
                            deviceNpub: agent.deviceNpub,
                            expectedOriginSignerNpub: tagOriginSigner,
                            expectedOriginId: tagOriginId
                        )
                    } else {
                        throw AgentControlCryptoError.invalidSignature("reseal missing desired_origin_sig provenance")
                    }
                    originSigner = tagOriginSigner
                    originId = tagOriginId
                    // Never allow server stripping state to clear a signed pending reseal.
                    effectiveState = (resealState == .pendingOwnerApproval || agent.state == .pendingOwnerApproval)
                        ? .pendingOwnerApproval : .active

                case .approve:
                    guard agent.state == .active else {
                        throw AgentControlCryptoError.invalidSignature("approve proof requires active state")
                    }
                    verifiedDesiredSigner = try AgentControlCrypto.verifySlotProof(
                        agent.desiredSig,
                        envelope: agent.desiredEnc,
                        ownerNpub: targetOwner,
                        slot: .desired,
                        subjectId: agent.agentId,
                        epoch: agent.desiredEnc.epoch,
                        rev: agent.desiredRev,
                        deviceNpub: agent.deviceNpub,
                        desiredMode: mode,
                        expectedSignerNpub: targetOwner
                    )
                    guard agent.desiredSignerNpub == targetOwner else {
                        throw AgentControlCryptoError.invalidSignature("approve desired_signer_npub must be owner")
                    }
                    originSigner = verifiedDesiredSigner
                    originId = agent.desiredSig.id
                    effectiveState = .active
                }

                let desiredAAD = try AgentControlAAD(
                    ownerNpub: targetOwner,
                    epoch: agent.desiredEnc.epoch,
                    slot: .desired,
                    subjectId: agent.agentId,
                    rev: agent.desiredRev
                )
                let desiredPlain = try AgentControlCrypto.open(agent.desiredEnc, key: key, aad: desiredAAD)
                let desired = try JSONDecoder().decode(AgentControlDesiredPayload.self, from: desiredPlain)
                try AgentControlValidation.validateDesired(desired, expectedAgentId: agent.agentId)

                var reportedPayload: AgentControlReportedPayload?
                var reportedSigner: String?
                if !agent.isReportedStale, let repEnc = agent.reportedEnc, let repSig = agent.reportedSig, agent.reportedRev > 0 {
                    do {
                        let verifiedDevice = try AgentControlCrypto.verifySlotProof(
                            repSig,
                            envelope: repEnc,
                            ownerNpub: targetOwner,
                            slot: .reported,
                            subjectId: agent.agentId,
                            epoch: repEnc.epoch,
                            rev: agent.reportedRev,
                            deviceNpub: agent.deviceNpub,
                            expectedSignerNpub: agent.deviceNpub
                        )
                        if repEnc.epoch == snapshot.currentEpoch {
                            let repAAD = try AgentControlAAD(
                                ownerNpub: targetOwner,
                                epoch: repEnc.epoch,
                                slot: .reported,
                                subjectId: agent.agentId,
                                rev: agent.reportedRev
                            )
                            let repPlain = try AgentControlCrypto.open(repEnc, key: key, aad: repAAD)
                            reportedPayload = try JSONDecoder().decode(AgentControlReportedPayload.self, from: repPlain)
                            reportedSigner = verifiedDevice
                        }
                    } catch {
                        failures.append(.init(slot: .reported, subjectId: agent.agentId, reason: error.localizedDescription))
                    }
                }
                decryptedAgents.append(
                    AgentControlDecryptedAgent(
                        record: agent,
                        desired: desired,
                        desiredPlaintext: desiredPlain,
                        verifiedDesiredSignerNpub: verifiedDesiredSigner,
                        desiredProofMode: mode,
                        originSignerNpub: originSigner,
                        originEventId: originId,
                        effectiveState: effectiveState,
                        reported: reportedPayload,
                        verifiedReportedSignerNpub: reportedSigner
                    )
                )
            } catch {
                failures.append(.init(slot: .desired, subjectId: agent.agentId, reason: error.localizedDescription))
            }
        }

        return AgentControlDecryptedSnapshot(
            ownerNpub: targetOwner,
            currentEpoch: snapshot.currentEpoch,
            policyRev: snapshot.policyRev,
            delegationPolicy: snapshot.delegationPolicy,
            devices: decryptedDevices,
            agents: decryptedAgents,
            cursor: snapshot.cursor,
            verificationFailures: failures
        )
    }

    // MARK: - Owner Lifecycle (Init, Pair Device, Policy, Atomic Rotate)

    /// Initializes the owner's control plane at `epoch = 1`, `policy_rev = 1` with an empty owner-signed policy
    /// and a self-wrapped random 32-byte key `K(1)`.
    @discardableResult
    public func initializeAccount() async throws -> AgentControlDecryptedSnapshot {
        try await identity.requireSigner(npub: signerNpub)
        let key = SyncCipher.randomKey()
        let policy = try AgentControlDelegationPolicy(v: 1, ownerNpub: signerNpub, policyRev: 1, delegates: []).normalized()
        let policySig = try await signPolicy(policy)
        let wrapped = try await wrapKey(key: key, ownerNpub: signerNpub, epoch: 1, recipientNpub: signerNpub)
        let request = AgentControlInitRequest(
            wrappedKey: wrapped,
            delegationPolicy: policy,
            delegationPolicySig: policySig
        )
        _ = try await sendJSON(method: "POST", path: Self.basePath + "/init", query: [], body: try Self.encodeJSON(request))
        cachedKeys[signerNpub] = (epoch: 1, key: key)
        epochFloors[signerNpub] = max(epochFloors[signerNpub] ?? 0, 1)
        policyRevFloors[signerNpub] = max(policyRevFloors[signerNpub] ?? 0, 1)
        return try await fetchSnapshot(ownerNpub: signerNpub)
    }

    /// Pairs a new hosting device (`expected_rev = 0`) by wrapping `K(epoch)` to `deviceNpub` and sealing initial metadata.
    public func pairDevice(
        deviceNpub: String,
        metadata: AgentControlDeviceMetadata,
        initializeIfMissing: Bool = true
    ) async throws -> AgentControlDecryptedSnapshot {
        try await identity.requireSigner(npub: signerNpub)
        guard AgentControlBech32.isValidLowercaseNpub(deviceNpub) else {
            throw AgentControlCryptoError.invalidNpub("device_npub")
        }
        let snapshot: AgentControlDecryptedSnapshot
        do {
            snapshot = try await fetchSnapshot(ownerNpub: signerNpub)
        } catch AgentControlClientError.accountNotInitialized where initializeIfMissing {
            snapshot = try await initializeAccount()
        }
        // Device metadata is mutable. Retain the independently signed owner
        // authorization across helper failures, app restarts and epoch changes.
        let receiptKey = "agentControl.ownerProof.\(client.origin).\(signerNpub).\(deviceNpub)"
        func registered(_ value: AgentControlDecryptedSnapshot) throws -> Bool {
            guard value.ownerNpub == signerNpub, value.verificationFailures.isEmpty else {
                throw AgentControlClientError.accessRevoked
            }
            let matches = value.devices.filter { $0.record.deviceNpub == deviceNpub }
            guard let device = matches.first else { return false }
            guard matches.count == 1, !device.record.isRevoked, !device.record.isStale,
                  device.metadata != nil else {
                throw AgentControlClientError.accessRevoked
            }
            if device.verifiedSignerNpub == signerNpub {
                UserDefaults.standard.set(try JSONEncoder().encode(device.record), forKey: receiptKey)
                return true
            }
            guard device.verifiedSignerNpub == deviceNpub,
                  let data = UserDefaults.standard.data(forKey: receiptKey),
                  let prior = try? JSONDecoder().decode(AgentControlDeviceRecord.self, from: data),
                  prior.deviceNpub == deviceNpub, prior.metaRev < device.record.metaRev,
                  let enc = prior.metaEnc, enc.epoch < value.currentEpoch, let proof = prior.metaSig,
                  (try? AgentControlCrypto.verifySlotProof(proof, envelope: enc, ownerNpub: signerNpub,
                      slot: .device, subjectId: deviceNpub, epoch: enc.epoch, rev: prior.metaRev)) == signerNpub
            else { throw AgentControlClientError.accessRevoked }
            return true
        }
        // A previous registration may have succeeded before local IPC failed.
        if try registered(snapshot) { return snapshot }
        guard let keyEntry = cachedKeys[signerNpub], keyEntry.epoch == snapshot.currentEpoch else {
            throw AgentControlClientError.keyUnavailable(epoch: snapshot.currentEpoch)
        }
        let wrapped = try await wrapKey(key: keyEntry.key, ownerNpub: signerNpub, epoch: snapshot.currentEpoch, recipientNpub: deviceNpub)
        let aad = try AgentControlAAD(ownerNpub: signerNpub, epoch: snapshot.currentEpoch, slot: .device, subjectId: deviceNpub, rev: 1)
        let metaEnc = try AgentControlCrypto.seal(try Self.encodeJSON(metadata), key: keyEntry.key, aad: aad)
        let metaSig = try await signSlot(envelope: metaEnc, ownerNpub: signerNpub, slot: .device, subjectId: deviceNpub, rev: 1)
        let req = AgentControlUpsertDeviceRequest(expectedRev: 0, metaEnc: metaEnc, metaSig: metaSig, wrappedKey: wrapped)
        _ = try await sendJSON(
            method: "PUT",
            path: "\(Self.basePath)/devices/\(deviceNpub)",
            query: [],
            body: try Self.encodeJSON(req)
        )
        let result = try await fetchSnapshot(ownerNpub: signerNpub)
        guard try registered(result) else { throw AgentControlClientError.accessRevoked }
        return result
    }

    public func updateDeviceMetadata(
        deviceNpub: String,
        expectedRev: Int64,
        metadata: AgentControlDeviceMetadata
    ) async throws {
        try await identity.requireSigner(npub: signerNpub)
        let (epoch, key) = try await currentKey(ownerNpub: signerNpub)
        let nextRev = expectedRev + 1
        let aad = try AgentControlAAD(ownerNpub: signerNpub, epoch: epoch, slot: .device, subjectId: deviceNpub, rev: nextRev)
        let metaEnc = try AgentControlCrypto.seal(try Self.encodeJSON(metadata), key: key, aad: aad)
        let metaSig = try await signSlot(envelope: metaEnc, ownerNpub: signerNpub, slot: .device, subjectId: deviceNpub, rev: nextRev)
        let req = AgentControlUpsertDeviceRequest(expectedRev: expectedRev, metaEnc: metaEnc, metaSig: metaSig, wrappedKey: nil)
        _ = try await sendJSON(
            method: "PUT",
            path: "\(Self.basePath)/devices/\(deviceNpub)",
            query: [],
            body: try Self.encodeJSON(req)
        )
    }

    /// Adds or widens delegates without removing any delegate, narrowing `allowed_devices`, or immediately
    /// expiring an active delegate (all of which require atomic `rotate`).
    public func updatePolicy(nextDelegates: [AgentControlDelegateRule], now: Date = Date()) async throws -> AgentControlDecryptedSnapshot {
        try await identity.requireSigner(npub: signerNpub)
        let snapshot = try await fetchSnapshot(ownerNpub: signerNpub, now: now)
        let nextPolicy = try AgentControlDelegationPolicy(
            v: 1,
            ownerNpub: signerNpub,
            policyRev: snapshot.policyRev + 1,
            delegates: nextDelegates
        ).normalized(expectedOwnerNpub: signerNpub)

        let oldByNpub = Dictionary(uniqueKeysWithValues: snapshot.delegationPolicy.delegates.map { ($0.npub, $0) })
        let newByNpub = Dictionary(uniqueKeysWithValues: nextPolicy.delegates.map { ($0.npub, $0) })
        for (oldNpub, oldRule) in oldByNpub {
            guard let newRule = newByNpub[oldNpub] else {
                throw AgentControlClientError.rotationRequired
            }
            if !oldRule.isExpired(at: now) && newRule.isExpired(at: now) {
                throw AgentControlClientError.rotationRequired
            }
            // Narrowing allowed_devices requires rotation.
            if oldRule.allowedDevices == ["*"] && newRule.allowedDevices != ["*"] {
                throw AgentControlClientError.rotationRequired
            }
            if oldRule.allowedDevices != ["*"] && newRule.allowedDevices != ["*"] {
                if !Set(oldRule.allowedDevices).isSubset(of: Set(newRule.allowedDevices)) {
                    throw AgentControlClientError.rotationRequired
                }
            }
        }

        guard let keyEntry = cachedKeys[signerNpub], keyEntry.epoch == snapshot.currentEpoch else {
            throw AgentControlClientError.keyUnavailable(epoch: snapshot.currentEpoch)
        }
        let policySig = try await signPolicy(nextPolicy)
        let added = nextPolicy.delegates.filter { oldByNpub[$0.npub] == nil && !$0.isExpired(at: now) }
        var wraps: [AgentControlKeyWrap] = []
        for rule in added {
            let wrapped = try await wrapKey(key: keyEntry.key, ownerNpub: signerNpub, epoch: snapshot.currentEpoch, recipientNpub: rule.npub)
            wraps.append(AgentControlKeyWrap(recipientNpub: rule.npub, wrappedKey: wrapped))
        }
        let req = AgentControlUpdatePolicyRequest(
            expectedPolicyRev: snapshot.policyRev,
            delegationPolicy: nextPolicy,
            delegationPolicySig: policySig,
            keyWraps: wraps.isEmpty ? nil : wraps
        )
        _ = try await sendJSON(
            method: "PUT",
            path: Self.basePath + "/policy",
            query: [],
            body: try Self.encodeJSON(req)
        )
        return try await fetchSnapshot(ownerNpub: signerNpub, now: now)
    }

    /// Atomic epoch rotation (`POST /api/v5/agent-control/rotate`) implementing Strengthened A:
    /// - Excludes revoked devices and expired/removed delegates from `key_wraps`.
    /// - Re-seals EVERY non-removed agent on surviving devices (including `pending_owner_approval`) with
    ///   unchanged decrypted plaintext and exact `purpose=reseal`, `state`, `origin_signer`, `origin_id` tags,
    ///   preserving original provenance across repeated rotations.
    /// - Optionally re-seals non-stale surviving devices (or omits `devices` so surviving hosts republish).
    public func rotate(
        revokeDevices: [String] = [],
        nextDelegates: [AgentControlDelegateRule]? = nil,
        resealDevices: Bool = false,
        now: Date = Date()
    ) async throws -> AgentControlDecryptedSnapshot {
        try await identity.requireSigner(npub: signerNpub)
        let snapshot = try await fetchSnapshot(ownerNpub: signerNpub, now: now)
        let nextEpoch = snapshot.currentEpoch + 1
        let revokedSet = Set(revokeDevices)
        let remainingDevices = snapshot.devices.filter { !$0.record.isRevoked && !revokedSet.contains($0.record.deviceNpub) }

        let effectiveDelegates: [AgentControlDelegateRule]
        var updatedPolicy: AgentControlDelegationPolicy?
        var updatedPolicySig: AgentControlProofEvent?
        var expectedPolicyRev: Int64?
        if let nextDelegates {
            let policy = try AgentControlDelegationPolicy(
                v: 1,
                ownerNpub: signerNpub,
                policyRev: snapshot.policyRev + 1,
                delegates: nextDelegates
            ).normalized(expectedOwnerNpub: signerNpub)
            updatedPolicy = policy
            updatedPolicySig = try await signPolicy(policy)
            expectedPolicyRev = snapshot.policyRev
            effectiveDelegates = policy.delegates
        } else {
            effectiveDelegates = snapshot.delegationPolicy.delegates
        }

        let nextKey = SyncCipher.randomKey()
        var recipients = Set<String>([signerNpub])
        for dev in remainingDevices { recipients.insert(dev.record.deviceNpub) }
        for del in effectiveDelegates where !del.isExpired(at: now) { recipients.insert(del.npub) }
        recipients.subtract(revokedSet)

        var keyWraps: [AgentControlKeyWrap] = []
        for recipient in recipients.sorted() {
            let wrapped = try await wrapKey(key: nextKey, ownerNpub: signerNpub, epoch: nextEpoch, recipientNpub: recipient)
            keyWraps.append(AgentControlKeyWrap(recipientNpub: recipient, wrappedKey: wrapped))
        }

        var resealedDevicesList: [AgentControlRotateRequest.ResealedDevice]? = nil
        if resealDevices {
            var list: [AgentControlRotateRequest.ResealedDevice] = []
            for dev in remainingDevices {
                guard let plain = dev.metadataPlaintext else { continue }
                let nextRev = dev.record.metaRev + 1
                let aad = try AgentControlAAD(
                    ownerNpub: signerNpub,
                    epoch: nextEpoch,
                    slot: .device,
                    subjectId: dev.record.deviceNpub,
                    rev: nextRev
                )
                let enc = try AgentControlCrypto.seal(plain, key: nextKey, aad: aad)
                let sig = try await signSlot(
                    envelope: enc,
                    ownerNpub: signerNpub,
                    slot: .device,
                    subjectId: dev.record.deviceNpub,
                    rev: nextRev
                )
                list.append(.init(
                    deviceNpub: dev.record.deviceNpub,
                    expectedMetaRev: dev.record.metaRev,
                    metaEnc: enc,
                    metaSig: sig
                ))
            }
            if !list.isEmpty { resealedDevicesList = list }
        }

        var resealedAgents: [AgentControlRotateRequest.ResealedAgent] = []
        let survivingDeviceNpubs = Set(remainingDevices.map(\.record.deviceNpub))
        for agent in snapshot.agents where agent.record.state != .removed && survivingDeviceNpubs.contains(agent.record.deviceNpub) {
            let nextRev = agent.record.desiredRev + 1
            let preservedState: AgentControlAgentState = agent.effectiveState == .pendingOwnerApproval ? .pendingOwnerApproval : .active
            let aad = try AgentControlAAD(
                ownerNpub: signerNpub,
                epoch: nextEpoch,
                slot: .desired,
                subjectId: agent.record.agentId,
                rev: nextRev
            )
            // Re-encrypt unchanged decrypted plaintext verbatim across rotation.
            let enc = try AgentControlCrypto.seal(agent.desiredPlaintext, key: nextKey, aad: aad)
            let sig = try await signSlot(
                envelope: enc,
                ownerNpub: signerNpub,
                slot: .desired,
                subjectId: agent.record.agentId,
                rev: nextRev,
                deviceNpub: agent.record.deviceNpub,
                desiredMode: .reseal(
                    state: preservedState,
                    originSignerNpub: agent.originSignerNpub,
                    originId: agent.originEventId
                )
            )
            resealedAgents.append(.init(
                agentId: agent.record.agentId,
                expectedDesiredRev: agent.record.desiredRev,
                desiredEnc: enc,
                desiredSig: sig
            ))
        }

        let req = AgentControlRotateRequest(
            expectedEpoch: snapshot.currentEpoch,
            revokeDevices: revokeDevices.isEmpty ? nil : revokeDevices,
            delegationPolicy: updatedPolicy,
            delegationPolicySig: updatedPolicySig,
            expectedPolicyRev: expectedPolicyRev,
            keyWraps: keyWraps,
            agents: resealedAgents,
            devices: resealedDevicesList
        )
        _ = try await sendJSON(
            method: "POST",
            path: Self.basePath + "/rotate",
            query: [],
            body: try Self.encodeJSON(req)
        )
        cachedKeys[signerNpub] = (epoch: nextEpoch, key: nextKey)
        epochFloors[signerNpub] = max(epochFloors[signerNpub] ?? 0, nextEpoch)
        if let updatedPolicy {
            policyRevFloors[signerNpub] = max(policyRevFloors[signerNpub] ?? 0, updatedPolicy.policyRev)
        }
        return try await fetchSnapshot(ownerNpub: signerNpub, now: now)
    }

    // MARK: - Agent Mutations (Owner or Authorized Delegate)

    public func createAgent(
        agentId: String = UUID().uuidString.lowercased(),
        deviceNpub: String,
        desired: AgentControlDesiredPayload,
        agentNpub: String? = nil,
        state: AgentControlAgentState = .active,
        ownerNpub: String? = nil
    ) async throws {
        try await identity.requireSigner(npub: signerNpub)
        let targetOwner = ownerNpub ?? signerNpub
        try AgentControlValidation.validateDesired(desired, expectedAgentId: agentId)
        let (epoch, key) = try await currentKey(ownerNpub: targetOwner)
        let aad = try AgentControlAAD(ownerNpub: targetOwner, epoch: epoch, slot: .desired, subjectId: agentId, rev: 1)
        let enc = try AgentControlCrypto.seal(try Self.encodeJSON(desired), key: key, aad: aad)
        let sig = try await signSlot(
            envelope: enc,
            ownerNpub: targetOwner,
            slot: .desired,
            subjectId: agentId,
            rev: 1,
            deviceNpub: deviceNpub,
            desiredMode: .standard(state: state)
        )
        let req = AgentControlCreateAgentRequest(
            agentId: agentId,
            deviceNpub: deviceNpub,
            agentNpub: agentNpub,
            state: state,
            desiredEnc: enc,
            desiredSig: sig
        )
        var query: [URLQueryItem] = []
        if let ownerNpub, ownerNpub != signerNpub {
            query.append(URLQueryItem(name: "owner", value: ownerNpub))
        }
        _ = try await sendJSON(
            method: "POST",
            path: Self.basePath + "/agents",
            query: query,
            body: try Self.encodeJSON(req)
        )
    }

    /// Ordinary desired config update (or explicit owner removal with `state: .removed`).
    /// Cannot clear `pending_owner_approval` — use `approvePendingAgent` with exact `proposalId`.
    public func updateDesired(
        agentId: String,
        deviceNpub: String,
        expectedDesiredRev: Int64,
        desired: AgentControlDesiredPayload,
        state: AgentControlAgentState? = nil,
        ownerNpub: String? = nil
    ) async throws {
        try await identity.requireSigner(npub: signerNpub)
        let targetOwner = ownerNpub ?? signerNpub
        try AgentControlValidation.validateDesired(desired, expectedAgentId: agentId)
        let (epoch, key) = try await currentKey(ownerNpub: targetOwner)
        let nextRev = expectedDesiredRev + 1
        let aad = try AgentControlAAD(ownerNpub: targetOwner, epoch: epoch, slot: .desired, subjectId: agentId, rev: nextRev)
        let enc = try AgentControlCrypto.seal(try Self.encodeJSON(desired), key: key, aad: aad)
        let sig = try await signSlot(
            envelope: enc,
            ownerNpub: targetOwner,
            slot: .desired,
            subjectId: agentId,
            rev: nextRev,
            deviceNpub: deviceNpub,
            desiredMode: .standard(state: state)
        )
        let req = AgentControlPutDesiredRequest(
            expectedDesiredRev: expectedDesiredRev,
            desiredEnc: enc,
            desiredSig: sig,
            state: state
        )
        var query: [URLQueryItem] = []
        if let ownerNpub, ownerNpub != signerNpub {
            query.append(URLQueryItem(name: "owner", value: ownerNpub))
        }
        _ = try await sendJSON(
            method: "PUT",
            path: "\(Self.basePath)/agents/\(agentId)/desired",
            query: query,
            body: try Self.encodeJSON(req)
        )
    }

    /// Explicit owner approval of a pending proposal (Strengthened A):
    /// signs `desired_rev + 1` with `["purpose", "approve"]`, `["proposal_id", proposalId]` and `state = "active"`,
    /// binding approval to the exact reviewed pending `desired_sig.id`.
    public func approvePendingAgent(
        agentId: String,
        deviceNpub: String,
        expectedDesiredRev: Int64,
        proposalId: String,
        approvedDesired: AgentControlDesiredPayload,
        rawApprovedPlaintext: Data? = nil
    ) async throws {
        try await identity.requireSigner(npub: signerNpub)
        guard AgentControlCrypto.isEventIdHex(proposalId) else {
            throw AgentControlCryptoError.invalidSignature("proposal_id must be a 64-char lowercase hex event id")
        }
        try AgentControlValidation.validateDesired(approvedDesired, expectedAgentId: agentId)
        let (epoch, key) = try await currentKey(ownerNpub: signerNpub)
        let nextRev = expectedDesiredRev + 1
        let aad = try AgentControlAAD(ownerNpub: signerNpub, epoch: epoch, slot: .desired, subjectId: agentId, rev: nextRev)
        let snapshot = try await fetchSnapshot(ownerNpub: signerNpub)
        guard snapshot.currentEpoch == epoch,
              let pending = snapshot.agents.first(where: { $0.record.agentId == agentId }),
              pending.record.deviceNpub == deviceNpub, pending.record.desiredRev == expectedDesiredRev,
              pending.effectiveState == .pendingOwnerApproval, pending.record.desiredSig.id == proposalId,
              pending.desired == approvedDesired,
              rawApprovedPlaintext == nil || rawApprovedPlaintext == pending.desiredPlaintext else {
            throw AgentControlCryptoError.invalidSignature("Proposal changed or is not pending")
        }
        let plaintext = pending.desiredPlaintext
        let enc = try AgentControlCrypto.seal(plaintext, key: key, aad: aad)
        let sig = try await signSlot(
            envelope: enc,
            ownerNpub: signerNpub,
            slot: .desired,
            subjectId: agentId,
            rev: nextRev,
            deviceNpub: deviceNpub,
            desiredMode: .approve(proposalId: proposalId)
        )
        let req = AgentControlPutDesiredRequest(
            expectedDesiredRev: expectedDesiredRev,
            desiredEnc: enc,
            desiredSig: sig,
            state: .active
        )
        _ = try await sendJSON(
            method: "PUT",
            path: "\(Self.basePath)/agents/\(agentId)/desired",
            query: [],
            body: try Self.encodeJSON(req)
        )
    }

    /// V1 has no signed reject operation. Keep the installed API fail-closed.
    public func revertPendingAgent(
        agentId: String,
        deviceNpub: String,
        expectedDesiredRev: Int64,
        proposalId: String,
        priorDesired: AgentControlDesiredPayload
    ) async throws {
        throw AgentControlClientError.rejectionUnsupported
    }

    // MARK: - SSE Stream (`GET /api/v5/agent-control/stream`)

    public func streamRequest(cursor: String? = nil, ownerNpub: String? = nil) async throws -> URLRequest {
        try await identity.requireSigner(npub: signerNpub)
        var query: [URLQueryItem] = []
        if let cursor, !cursor.isEmpty {
            query.append(URLQueryItem(name: "cursor", value: cursor))
        }
        if let ownerNpub, ownerNpub != signerNpub {
            query.append(URLQueryItem(name: "owner", value: ownerNpub))
        }
        var request = try await client.signed(
            method: "GET",
            path: Self.basePath + "/stream",
            query: query,
            appNpub: nil,
            jsonBody: nil
        )
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 90
        return request
    }

    public func openStream(
        cursor: String? = nil,
        ownerNpub: String? = nil,
        transport: EventStreamTransport
    ) async throws -> AsyncThrowingStream<AgentControlStreamEvent, Error> {
        let request = try await streamRequest(cursor: cursor, ownerNpub: ownerNpub)
        let (response, chunks) = try await transport.open(request)
        if response.statusCode != 200 {
            var body = Data()
            for try await chunk in chunks {
                body.append(chunk)
                if body.count >= 4096 { break }
            }
            chunks.cancel()
            throw Self.classifyHTTPError(status: response.statusCode, data: body)
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                var parser = SSEParser()
                do {
                    for try await chunk in chunks {
                        try Task.checkCancellation()
                        for frame in try parser.feed(chunk) {
                            let data = Data(frame.data.utf8)
                            switch frame.event {
                            case "ready":
                                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                                let cur = (obj?["cursor"] as? NSNumber).map { String($0.int64Value) } ?? (obj?["cursor"] as? String)
                                continuation.yield(.ready(cursor: cur, sessionExpiresAt: obj?["session_expires_at"] as? String))
                            case "event":
                                if let notice = try? AgentControlStreamNotice.parse(data: data) {
                                    continuation.yield(.event(notice))
                                }
                            case "session_expired":
                                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                                let cur = (obj?["cursor"] as? NSNumber).map { String($0.int64Value) } ?? (obj?["cursor"] as? String)
                                continuation.yield(.sessionExpired(cursor: cur))
                                chunks.cancel()
                                continuation.finish()
                                return
                            case "error":
                                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                                let code = (obj?["code"] as? String) ?? (obj?["error"] as? String) ?? "stream_error"
                                continuation.yield(.terminalError(code: code))
                                chunks.cancel()
                                continuation.finish()
                                return
                            default:
                                break
                            }
                        }
                        _ = parser.takeComments()
                    }
                    continuation.finish()
                } catch {
                    chunks.cancel()
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                chunks.cancel()
            }
        }
    }

    // MARK: - Internals

    private func resolveKey(snapshot: AgentControlSnapshot, ownerNpub: String) async throws -> Data {
        if let cached = cachedKeys[ownerNpub], cached.epoch == snapshot.currentEpoch {
            return cached.key
        }
        guard let wrap = snapshot.myKeyWrap else {
            throw AgentControlClientError.keyUnavailable(epoch: snapshot.currentEpoch)
        }
        let wrapEpoch = wrap.epoch ?? snapshot.currentEpoch
        guard wrapEpoch == snapshot.currentEpoch else {
            throw AgentControlClientError.keyUnavailable(epoch: snapshot.currentEpoch)
        }
        let wrapperNpub = wrap.wrapperNpub ?? ownerNpub
        let unwrapped = try await unwrapKey(wrap.wrappedKey, ownerNpub: ownerNpub, epoch: snapshot.currentEpoch, wrapperNpub: wrapperNpub)
        cachedKeys[ownerNpub] = (epoch: snapshot.currentEpoch, key: unwrapped)
        return unwrapped
    }

    private func currentKey(ownerNpub: String) async throws -> (epoch: Int, key: Data) {
        if let cached = cachedKeys[ownerNpub] {
            return cached
        }
        let snapshot = try await fetchSnapshot(ownerNpub: ownerNpub)
        guard let cached = cachedKeys[ownerNpub], cached.epoch == snapshot.currentEpoch else {
            throw AgentControlClientError.keyUnavailable(epoch: snapshot.currentEpoch)
        }
        return cached
    }

    private func wrapKey(key: Data, ownerNpub: String, epoch: Int, recipientNpub: String) async throws -> String {
        guard let peerHex = AgentControlBech32.publicKeyHex(npub: recipientNpub),
              let meHex = AgentControlBech32.publicKeyHex(npub: signerNpub) else {
            throw AgentControlCryptoError.invalidNpub("wrap recipient or signer")
        }
        let plain = try AgentControlCrypto.wrapKeyPlaintext(ownerNpub: ownerNpub, epoch: epoch, key: key)
        return try await identity.nip44(.encrypt(peer: peerHex, plaintext: plain), expectedPublicKey: meHex)
    }

    private func unwrapKey(_ wrapped: String, ownerNpub: String, epoch: Int, wrapperNpub: String) async throws -> Data {
        try AgentControlCrypto.validateNip44V2Payload(wrapped)
        guard let peerHex = AgentControlBech32.publicKeyHex(npub: wrapperNpub),
              let meHex = AgentControlBech32.publicKeyHex(npub: signerNpub) else {
            throw AgentControlCryptoError.invalidNpub("unwrap wrapper or signer")
        }
        let plain = try await identity.nip44(.decrypt(peer: peerHex, payload: wrapped), expectedPublicKey: meHex)
        return try AgentControlCrypto.parseWrapKeyPlaintext(plain, expectedOwnerNpub: ownerNpub, expectedEpoch: epoch)
    }

    private func signSlot(
        envelope: AgentControlEnvelope,
        ownerNpub: String,
        slot: AgentControlSlot,
        subjectId: String,
        rev: Int64,
        deviceNpub: String? = nil,
        desiredMode: AgentControlDesiredProofMode? = nil
    ) async throws -> AgentControlProofEvent {
        let tags = try AgentControlCrypto.slotProofTags(
            ownerNpub: ownerNpub,
            slot: slot,
            subjectId: subjectId,
            epoch: envelope.epoch,
            rev: rev,
            deviceNpub: deviceNpub,
            desiredMode: desiredMode
        )
        let event = try await identity.sign(NostrEventTemplate(
            kind: AgentControlCrypto.proofKind,
            tags: tags,
            content: envelope.signedContent
        ))
        return AgentControlProofEvent(
            id: event.id,
            pubkey: event.pubkey,
            created_at: Int64(event.created_at),
            kind: event.kind,
            tags: event.tags,
            content: event.content,
            sig: event.sig
        )
    }

    private func signPolicy(_ policy: AgentControlDelegationPolicy) async throws -> AgentControlProofEvent {
        let norm = try policy.normalized()
        let content = try norm.signedContent()
        let event = try await identity.sign(NostrEventTemplate(
            kind: AgentControlCrypto.proofKind,
            tags: norm.proofTags(),
            content: content
        ))
        return AgentControlProofEvent(
            id: event.id,
            pubkey: event.pubkey,
            created_at: Int64(event.created_at),
            kind: event.kind,
            tags: event.tags,
            content: event.content,
            sig: event.sig
        )
    }

    private func isAuthorizedDesiredSigner(
        _ signer: String,
        ownerNpub: String,
        deviceNpub: String,
        policy: AgentControlDelegationPolicy,
        now: Date
    ) -> Bool {
        if signer == ownerNpub { return true }
        guard let rule = policy.activeDelegate(npub: signer, at: now) else { return false }
        return rule.permitsDevice(deviceNpub) && (rule.hasScope(.configure) || rule.hasScope(.createAgent))
    }

    private func sendJSON(method: String, path: String, query: [URLQueryItem], body: Data?) async throws -> Data {
        let (status, data) = try await client.exchange(
            method: method,
            path: path,
            appNpub: nil,
            jsonBody: body,
            query: query
        )
        guard (200..<300).contains(status) else {
            throw Self.classifyHTTPError(status: status, data: data)
        }
        return data
    }

    private static func classifyHTTPError(status: Int, data: Data) -> AgentControlClientError {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let code = (obj?["code"] as? String) ?? (obj?["error"] as? String)
        let message = obj?["message"] as? String
        switch (status, code) {
        case (404, "account_not_initialized"): return .accountNotInitialized
        case (409, "rotation_required"): return .rotationRequired
        case (409, "already_initialized"): return .alreadyInitialized
        case (409, "revision_conflict"): return .revisionConflict(message)
        case (409, "epoch_mismatch"): return .epochMismatch(message)
        case (410, "cursor_expired"): return .cursorExpired
        case (403, "delegate_scope_denied"): return .delegateScopeDenied(message)
        case (403, "device_revoked"), (403, "delegate_expired"), (403, "forbidden"): return .accessRevoked
        default: return .http(status: status, code: code, message: message)
        }
    }

    private static func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
