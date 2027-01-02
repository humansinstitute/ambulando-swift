import AmbulandoSyncCrypto
import Foundation

/// Durable per-agent reconciliation baseline and pending-approval latch stored in host SQLite `settings`.
/// Retains the exact pending proposal event ID (`pendingProposalId`) and original provenance (`pendingOriginId`,
/// `pendingOriginSigner`) across repeated epoch rotations so neither a server stripping `state` nor a reseal
/// can bypass explicit owner approval.
public struct AgentControlAppliedState: Codable, Sendable, Equatable {
    public var agentId: String
    public var localRecordId: String
    public var appliedDesiredRev: Int64
    public var appliedDesired: AgentControlDesiredPayload?
    /// Active pending-approval latch: current pending `desired_sig.id` (updated across reseals).
    public var pendingBytes: Data?
    public var removed: Bool?
    public var removalReportedEpoch: Int?
    public var eventId: String?
    // The scoped applied-state row atomically carries this intent and its exact
    // signed event. Nil means consumed, superseded or no start requested.
    var activationStopGeneration: String?
    var requiredScope: AgentControlDelegateScope?
    var requiresEscalation: Bool?
    public var pendingProposalId: String?
    /// Original unrotated event ID of the pending proposal.
    public var pendingOriginId: String?
    /// Original signer npub of the pending proposal.
    public var pendingOriginSigner: String?
    public var pendingDesiredRev: Int64?
    public var pendingReason: String?
    public var pendingDesired: AgentControlDesiredPayload?

    public init(
        agentId: String,
        localRecordId: String,
        appliedDesiredRev: Int64,
        appliedDesired: AgentControlDesiredPayload?,
        pendingProposalId: String? = nil,
        pendingOriginId: String? = nil,
        pendingOriginSigner: String? = nil,
        pendingDesiredRev: Int64? = nil,
        pendingReason: String? = nil,
        pendingDesired: AgentControlDesiredPayload? = nil
    ) {
        self.agentId = agentId
        self.localRecordId = localRecordId
        self.appliedDesiredRev = appliedDesiredRev
        self.appliedDesired = appliedDesired
        self.pendingProposalId = pendingProposalId
        self.pendingOriginId = pendingOriginId
        self.pendingOriginSigner = pendingOriginSigner
        self.pendingDesiredRev = pendingDesiredRev
        self.pendingReason = pendingReason
        self.pendingDesired = pendingDesired
    }

    public var hasPendingLatch: Bool {
        pendingProposalId != nil || pendingDesiredRev != nil
    }
}

/// Summary of one reconciliation pass over a verified control-plane snapshot (for diagnostics and tests).
public struct AgentControlReconcileOutcome: Sendable, Equatable {
    public var appliedAgentIds: [String] = []
    public var pendingApprovalAgentIds: [String] = []
    public var removedAgentIds: [String] = []
    public var ignoredAgentIds: [String] = []
    public var republishedDeviceMetadata: Bool = false
    public var republishedReportedAgentIds: [String] = []
    public var deviceRevoked: Bool = false
    var needsReportRetry = false

    public init() {}
}

/// Headless host reconciler & approval gate for NStack Encrypted Agent Control Plane
/// (`agent-control-plane-v1` + Rev 1 §2.3 Strengthened A amendment).
///
/// Security invariants independently enforced locally on the host:
/// 1. Independently verifies owner-signed `delegation_policy_sig` and every `desired_sig` (exact kind `33362` tags).
/// 2. Never treats `purpose=reseal` as owner approval — even if the server strips `state` to `"active"`.
/// 3. Retains a durable pending latch (`pendingProposalId`, `pendingOriginId`) across repeated rotations.
/// 4. Requires explicit owner approval (`purpose=approve` + exact `proposal_id` matching the current pending
///    `desired_sig.id`) to clear a pending latch; ordinary writes cannot clear pending state.
/// 5. Rejects stale/substituted approvals, tampered tags, missing provenance, and unauthorized/expired delegates (fail closed).
public actor AgentControlPlaneReconciler {
    public typealias WorkspaceEnroller = @Sendable (LocalAgentHostEngine, WorkspaceEnrollmentBinding) async throws -> WorkspaceEnrollmentBinding

    private let registry: LocalAgentRegistry
    private let client: AgentControlPlaneClient
    private let hostDB: LocalAgentDatabase
    private let enrollWorkspace: WorkspaceEnroller

    var isRunning: Bool { loopTask != nil }
    private var loopTask: Task<Void, Never>?
    private var isReconciling = false
    private var reconcileWaiters: [CheckedContinuation<Void, Never>] = []
    private var reconcileRequested = false
    private var lastPublishedDeviceEpoch: Int = 0
    private var lastCursor: String?

    public init(
        registry: LocalAgentRegistry,
        client: AgentControlPlaneClient,
        hostDB: LocalAgentDatabase,
        enrollWorkspace: WorkspaceEnroller? = nil
    ) {
        self.registry = registry
        self.client = client
        self.hostDB = hostDB
        self.enrollWorkspace = enrollWorkspace ?? { engine, binding in
            try await engine.enrollWorkspace(binding)
        }
    }

    // MARK: - Background SSE Loop

    public func start() {
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    public func stop() async {
        loopTask?.cancel()
        loopTask = nil
        reconcileRequested = false
        await client.clearCachedKey()
    }

    private func withReconcileLock<T>(_ body: () async throws -> T) async rethrows -> T {
        while isReconciling {
            await withCheckedContinuation { reconcileWaiters.append($0) }
        }
        isReconciling = true
        defer {
            isReconciling = false
            if !reconcileWaiters.isEmpty {
                reconcileWaiters.removeFirst().resume()
            }
        }
        return try await body()
    }

    private func fetchAndReconcile(forceRepublishForEpoch: Bool = false) async throws -> AgentControlReconcileOutcome {
        try await withReconcileLock {
            let verified = try await client.fetchSnapshot()
            lastCursor = verified.snapshot.cursor
            return try await reconcileSnapshot(verified, forceRepublishForEpoch: forceRepublishForEpoch)
        }
    }

    /// Triggers an immediate snapshot reconciliation while the background loop is running
    /// (for example right after explicit local agent adoption so `PUT /reported` publishes promptly).
    public func triggerReconcile() async {
        guard loopTask != nil else { return }
        reconcileRequested = true
        await withReconcileLock {
            while reconcileRequested && loopTask != nil && !Task.isCancelled {
                reconcileRequested = false
                do {
                    let verified = try await client.fetchSnapshot()
                    lastCursor = verified.snapshot.cursor
                    let outcome = try await reconcileSnapshot(verified)
                    if outcome.deviceRevoked {
                        await client.clearCachedKey()
                        loopTask?.cancel()
                        loopTask = nil
                        return
                    }
                } catch AgentControlHostError.accessRevoked(let code) {
                    await client.revokeAccess()
                    hostDB.log("warn", category: "control-plane", "Control plane access revoked (\(code)) during triggered reconcile.")
                    loopTask?.cancel()
                    loopTask = nil
                    return
                } catch is CancellationError {
                    return
                } catch {
                    hostDB.log("warn", category: "control-plane", "Triggered control-plane reconcile failed: \(SecretRedactor.redact(error.localizedDescription))")
                }
            }
        }
    }

    private func observeRevocation() async {
        let prefix = appliedStateKey("")
        await client.observeRevocation { [weak registry, hostDB] in
            guard let registry else { return }
            await Self.quarantineManagedEngines(registry, hostDB: hostDB, prefix: prefix)
        }
    }

    private static func quarantineManagedEngines(_ registry: LocalAgentRegistry, hostDB: LocalAgentDatabase,
                                                 prefix: String) async {
        let records = await registry.records
        let engines = await registry.engines
        var affected: [LocalAgentHostEngine] = []
        for record in records {
            guard let id = record.controlPlaneAgentId, let engine = engines[record.id] else { continue }
            let scope = prefix + id
            if let binding = record.provisioning {
                guard binding.scope == SHA256Hex.of(scope) else { continue }
            } else {
                guard (try? hostDB.getSetting(scope))?.isEmpty == false else { continue }
            }
            // Fence every retained reference before awaiting any job cancellation.
            do {
                try engine.db.setSetting("control_plane_revoked", value: "1")
                try engine.db.setSetting("control_plane_quarantine", value: "1")
            } catch {
                hostDB.log("error", category: "control-plane", "Could not persist agent quarantine.")
            }
            affected.append(engine)
        }
        for engine in affected { await engine.revokeControlPlaneAccess() }
    }

    private func runLoop() async {
        defer { if !Task.isCancelled { loopTask = nil } }
        await observeRevocation()
        var backoffSeconds: Double = 1.0
        while !Task.isCancelled {
            do {
                let outcome = try await fetchAndReconcile()
                if outcome.deviceRevoked {
                    await client.clearCachedKey()
                    hostDB.log("warn", category: "control-plane", "Device was revoked on the agent control plane; stopping sync loop.")
                    return
                }
                if outcome.needsReportRetry { throw ReportFailure() }
                backoffSeconds = 1.0

                let stream = try await client.streamEvents(cursor: lastCursor)
                for try await event in stream {
                    if Task.isCancelled { return }
                    switch event {
                    case .ready(let readyCursor, _):
                        if let readyCursor { lastCursor = readyCursor }
                        backoffSeconds = 1.0
                    case .event(let notice):
                        lastCursor = String(notice.cursor)
                        switch notice.eventType {
                        case .epochRotated:
                            await client.clearCachedKey()
                            let rotOutcome = try await fetchAndReconcile(forceRepublishForEpoch: true)
                            if rotOutcome.needsReportRetry { throw ReportFailure() }
                            if rotOutcome.deviceRevoked {
                                await client.clearCachedKey()
                                return
                            }
                        case .policyUpdated, .agentDesired, .deviceUpdated:
                            let updateOutcome = try await fetchAndReconcile()
                            if updateOutcome.needsReportRetry { throw ReportFailure() }
                            if updateOutcome.deviceRevoked {
                                await client.clearCachedKey()
                                return
                            }
                        case .agentReported:
                            break
                        }
                    case .sessionExpired(let expiredCursor):
                        if let expiredCursor { lastCursor = expiredCursor }
                    case .terminalError(let code):
                        if code == "access_revoked" || code == "device_revoked" {
                            await client.revokeAccess()
                            hostDB.log("warn", category: "control-plane", "Control plane stream terminated with \(code).")
                            return
                        }
                        if code == "cursor_expired" {
                            lastCursor = nil
                        }
                    }
                }
            } catch AgentControlHostError.accessRevoked(let code) {
                await client.revokeAccess()
                hostDB.log("warn", category: "control-plane", "Control plane access revoked (\(code)); stopping headless sync.")
                return
            } catch AgentControlHostError.cursorExpired {
                lastCursor = nil
                backoffSeconds = 1.0
            } catch is CancellationError {
                return
            } catch {
                hostDB.log("warn", category: "control-plane", "Control plane sync error: \(SecretRedactor.redact(error.localizedDescription))")
                let sleepDuration = backoffSeconds
                backoffSeconds = min(backoffSeconds * 2.0, 60.0)
                try? await Task.sleep(for: .seconds(sleepDuration))
            }
        }
    }

    // MARK: - Snapshot Reconciliation

    @discardableResult
    public func reconcileSnapshot(
        _ verified: VerifiedHostControlSnapshot,
        forceRepublishForEpoch: Bool = false,
        now: Date = Date()
    ) async throws -> AgentControlReconcileOutcome {
        var outcome = AgentControlReconcileOutcome()
        let snapshot = verified.snapshot
        let deviceNpub = client.deviceIdentity.npub
        let ownerNpub = client.pairing.ownerNpub

        await observeRevocation()
        guard snapshot.ownerNpub == ownerNpub else { throw AgentControlHostError.notPaired }
        if snapshot.devices.contains(where: { $0.deviceNpub == deviceNpub && $0.isRevoked }) {
            await client.revokeAccess()
            outcome.deviceRevoked = true
            return outcome
        }

        try await client.requireAccess()
        let epochFloor = try await client.persistedEpochFloor()
        let policyFloor = try await client.persistedPolicyRevFloor()
        guard verified.epoch == snapshot.currentEpoch, verified.epoch >= epochFloor else {
            throw AgentControlCryptoError.rollbackDetected(field: "current_epoch", incoming: Int64(verified.epoch), floor: Int64(epochFloor))
        }
        guard snapshot.policyRev >= policyFloor else {
            throw AgentControlCryptoError.rollbackDetected(field: "policy_rev", incoming: snapshot.policyRev, floor: policyFloor)
        }
        let policy = snapshot.delegationPolicy

        for agent in snapshot.agents where agent.deviceNpub == deviceNpub {
            do {
                try await reconcileAgent(
                    agent,
                    ownerNpub: ownerNpub,
                    deviceNpub: deviceNpub,
                    policy: policy,
                    epoch: verified.epoch,
                    key: verified.key,
                    forceRepublishForEpoch: forceRepublishForEpoch,
                    now: now,
                    outcome: &outcome
                )
            } catch AgentControlHostError.accessRevoked(let code) {
                await client.revokeAccess()
                throw AgentControlHostError.accessRevoked(code: code)
            } catch {
                if error is ReportFailure { outcome.needsReportRetry = true }
                hostDB.log(
                    "warn",
                    category: "control-plane",
                    "Ignored or failed reconciliation for agent \(agent.agentId): \(SecretRedactor.redact(error.localizedDescription))"
                )
                outcome.ignoredAgentIds.append(agent.agentId)
            }
        }

        // Republish device metadata if stale/missing (rotation invalidated it) or sealed under an older epoch.
        if let myDevice = snapshot.devices.first(where: { $0.deviceNpub == deviceNpub }) {
            let needsEpochReseal = forceRepublishForEpoch
                || myDevice.isStale
                || myDevice.metaEnc?.epoch != verified.epoch
                || (lastPublishedDeviceEpoch > 0 && lastPublishedDeviceEpoch < verified.epoch)
            if needsEpochReseal {
                let meta = await buildDeviceMetadata()
                try await client.publishDeviceMetadata(
                    meta,
                    expectedRev: myDevice.metaRev,
                    epoch: verified.epoch,
                    key: verified.key
                )
                lastPublishedDeviceEpoch = verified.epoch
                outcome.republishedDeviceMetadata = true
            } else if lastPublishedDeviceEpoch == 0 {
                lastPublishedDeviceEpoch = verified.epoch
            }
        }

        return outcome
    }

    // MARK: - Single Agent Reconciliation & Strengthened A Approval Gate

    private enum SignerAuthority {
        case owner
        case delegate(AgentControlDelegateRule)
    }

    private func resolveAuthority(
        signerNpub: String,
        ownerNpub: String,
        deviceNpub: String,
        policy: AgentControlDelegationPolicy,
        now: Date
    ) -> SignerAuthority? {
        if signerNpub == ownerNpub {
            return .owner
        }
        guard let rule = policy.activeDelegate(npub: signerNpub, at: now),
              rule.permitsDevice(deviceNpub) else {
            return nil
        }
        return .delegate(rule)
    }

    private func reconcileAgent(
        _ agent: AgentControlAgentRecord,
        ownerNpub: String,
        deviceNpub: String,
        policy: AgentControlDelegationPolicy,
        epoch: Int,
        key: Data,
        forceRepublishForEpoch: Bool,
        now: Date,
        outcome: inout AgentControlReconcileOutcome
    ) async throws {
        // 1. Envelope must match current epoch and parse exact Strengthened A tag mode.
        guard agent.desiredRev > 0, agent.desiredEnc.epoch > 0,
              agent.desiredEnc.epoch == epoch || (agent.state == .removed && agent.desiredEnc.epoch < epoch) else {
            outcome.ignoredAgentIds.append(agent.agentId)
            return
        }
        let proofMode: AgentControlDesiredProofMode
        do {
            proofMode = try AgentControlCrypto.parseDesiredProofMode(from: agent.desiredSig)
        } catch {
            outcome.ignoredAgentIds.append(agent.agentId)
            return
        }

        let existingState = try loadAppliedState(agentId: agent.agentId)
        let localRecord = await registry.record(controlPlaneAgentId: agent.agentId)
        // Never mint a brand new local keypair for a control-plane row that already pins an agent_npub;
        // existing local identities are bound only via explicit local adoption. Allow `.removed` rows through
        // so post-removal tombstone reporting can still retry or reseal after `localRecord` is deleted.
        if localRecord == nil && agent.agentNpub != nil && agent.state != .removed {
            outcome.ignoredAgentIds.append(agent.agentId)
            return
        }
        // A local ID from another pairing must never authorize mutation or removal.
        if let localRecord {
            let binding = localRecord.provisioning
            let scope = SHA256Hex.of(appliedStateKey(agent.agentId))
            guard localRecord.controlPlaneAgentId == agent.agentId,
                  binding == nil || binding?.scope == scope else {
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }
            let engine = try await registry.engine(id: localRecord.id)
            // A mismatched NStack agent_npub must never bind to or mutate a local agent.
            guard agent.agentNpub == nil || agent.agentNpub == engine.identity.npub else {
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }
            // Resume interrupted creation only while the original engine is
            // quarantined. A new proof must still pass create authorization below.
            if existingState == nil {
                guard let binding, try engine.db.getSetting("control_plane_quarantine") == "1",
                      agent.desiredRev > binding.revision ||
                        (agent.desiredRev == binding.revision && binding.event == agent.desiredSig.id) else {
                    outcome.ignoredAgentIds.append(agent.agentId)
                    return
                }
            }
        }
        if let state = existingState {
            let floor = max(state.appliedDesiredRev, state.pendingDesiredRev ?? 0)
            guard agent.desiredRev >= floor,
                  state.removed != true || agent.state == .removed,
                  agent.desiredRev != floor || (state.pendingProposalId ?? state.eventId) == agent.desiredSig.id else {
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }
        }
        let confirmed = try hostDB.getSetting(reportKey(agent.agentId)) == agent.desiredSig.id
        let reportedNeedsRepublish = !confirmed || forceRepublishForEpoch
            || agent.isReportedStale
            || agent.reportedEnc?.epoch != epoch

        // 2. Verify cryptographic proof according to exact mode.
        switch proofMode {
        case .reseal(let resealState, let originSigner, let originId):
            guard agent.state != .removed else {
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }
            // Reseal MUST be signed by owner_npub with exact 11 tags AND carry verified desired_origin_sig.
            do {
                _ = try AgentControlCrypto.verifySlotProof(
                    agent.desiredSig,
                    envelope: agent.desiredEnc,
                    ownerNpub: ownerNpub,
                    slot: .desired,
                    subjectId: agent.agentId,
                    epoch: epoch,
                    rev: agent.desiredRev,
                    deviceNpub: deviceNpub,
                    desiredMode: proofMode,
                    expectedSignerNpub: ownerNpub
                )
            } catch {
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }
            guard originSigner == agent.desiredSignerNpub,
                  let originSig = agent.desiredOriginSig else {
                hostDB.log("warn", category: "control-plane", "Rejected reseal for \(agent.agentId): missing or mismatched origin provenance.")
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }
            do {
                try AgentControlCrypto.verifyOriginDesiredProof(
                    originSig,
                    ownerNpub: ownerNpub,
                    agentId: agent.agentId,
                    deviceNpub: deviceNpub,
                    expectedOriginSignerNpub: originSigner,
                    expectedOriginId: originId
                )
            } catch {
                hostDB.log("warn", category: "control-plane", "Rejected reseal for \(agent.agentId): invalid desired_origin_sig.")
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }

            // Decrypt and validate desired payload.
            let desired = try openAndValidateDesired(agent: agent, ownerNpub: ownerNpub, epoch: epoch, key: key)

            // CRITICAL STRENGTHENED A INVARIANT:
            // Never treat purpose=reseal as owner approval, even if server stripped state to "active"!
            let hostHasPendingLatch = existingState?.hasPendingLatch == true
            let isPending = (resealState == .pendingOwnerApproval) || (agent.state == .pendingOwnerApproval) || hostHasPendingLatch

            if isPending {
                let bytes = try desiredBytes(agent, ownerNpub: ownerNpub, epoch: epoch, key: key)
                if let prior = existingState, prior.hasPendingLatch {
                    guard prior.pendingOriginId == originId, prior.pendingOriginSigner == originSigner,
                          prior.pendingBytes == bytes, prior.pendingDesired == desired else {
                        outcome.ignoredAgentIds.append(agent.agentId)
                        return
                    }
                }
                // Retain pending latch, advance pendingProposalId to the newly rotated desired_sig.id,
                // keep original originId & originSigner, and NEVER apply locally.
                let reason = existingState?.pendingReason
                    ?? (localRecord == nil ? "owner_approval_required_create" : "owner_approval_required_escalation")
                var updatedLatch = AgentControlAppliedState(
                    agentId: agent.agentId,
                    localRecordId: existingState?.localRecordId ?? localRecord?.id ?? "",
                    appliedDesiredRev: existingState?.appliedDesiredRev ?? 0,
                    appliedDesired: existingState?.appliedDesired,
                    pendingProposalId: agent.desiredSig.id,
                    pendingOriginId: existingState?.pendingOriginId ?? originId,
                    pendingOriginSigner: existingState?.pendingOriginSigner ?? originSigner,
                    pendingDesiredRev: agent.desiredRev,
                    pendingReason: reason,
                    pendingDesired: desired
                )
                updatedLatch.pendingBytes = bytes
                try saveAppliedState(updatedLatch)
                let needsReport = reportedNeedsRepublish
                    || existingState?.pendingProposalId != agent.desiredSig.id
                    || agent.state != .pendingOwnerApproval
                if needsReport {
                    let reported = try await buildPendingReportedPayload(
                        agentId: agent.agentId,
                        localRecord: localRecord,
                        appliedDesiredRev: existingState?.appliedDesiredRev ?? 0,
                        pendingDesiredRev: agent.desiredRev,
                        pendingReason: reason
                    )
                    try await publishReported(agent,
                        payload: reported,
                        agentNpub: reported.agentNpub,
                        state: .pendingOwnerApproval,
                        epoch: epoch,
                        key: key
                    )
                }
                outcome.pendingApprovalAgentIds.append(agent.agentId)
                return
            }

            // Active reseal continuity: resealState == .active, agent.state == .active, no pending latch.
            // Independently enforce original signer authorization; fail closed if prior authorization cannot be established.
            if let localRecord, let existingState, existingState.appliedDesired == desired {
                // Active continuity across rotation: already authorized and applied locally with unchanged plaintext.
                guard let authority = resolveAuthority(signerNpub: originSigner, ownerNpub: ownerNpub,
                    deviceNpub: deviceNpub, policy: policy, now: now),
                    permitsReplay(authority, existingState) else {
                    outcome.ignoredAgentIds.append(agent.agentId)
                    return
                }
                var updated = existingState
                updated.appliedDesiredRev = agent.desiredRev
                updated.eventId = agent.desiredSig.id
                try saveAppliedState(updated)
                let engine = try await registry.engine(id: localRecord.id)
                try await finishActivation(agent, desired: desired, engine: engine)
                if reportedNeedsRepublish {
                    let reported = try await buildReportedPayload(
                        agentId: agent.agentId,
                        engine: engine,
                        appliedDesiredRev: agent.desiredRev,
                        pendingDesiredRev: nil,
                        pendingReason: nil
                    )
                    try await publishReported(agent,
                        payload: reported,
                        agentNpub: engine.identity.npub,
                        state: .active,
                        epoch: epoch,
                        key: key
                    )
                    outcome.republishedReportedAgentIds.append(agent.agentId)
                }
                return
            }

            // Not yet locally applied with this exact config: independently evaluate original signer authority!
            guard let originAuthority = resolveAuthority(
                signerNpub: originSigner,
                ownerNpub: ownerNpub,
                deviceNpub: deviceNpub,
                policy: policy,
                now: now
            ) else {
                hostDB.log("warn", category: "control-plane", "Fail closed on reseal for \(agent.agentId): original signer \(originSigner) not authorized.")
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }
            try await enforceAuthorityAndApply(
                agent: agent,
                desired: desired,
                authority: originAuthority,
                originSigner: originSigner,
                originId: originId,
                existingState: existingState,
                localRecord: localRecord,
                epoch: epoch,
                key: key,
                reportedNeedsRepublish: reportedNeedsRepublish,
                outcome: &outcome
            )
            return

        case .approve(let proposalId):
            // Explicit owner approval of a pending proposal.
            guard agent.state == .active else {
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }
            do {
                _ = try AgentControlCrypto.verifySlotProof(
                    agent.desiredSig,
                    envelope: agent.desiredEnc,
                    ownerNpub: ownerNpub,
                    slot: .desired,
                    subjectId: agent.agentId,
                    epoch: epoch,
                    rev: agent.desiredRev,
                    deviceNpub: deviceNpub,
                    desiredMode: proofMode,
                    expectedSignerNpub: ownerNpub
                )
            } catch {
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }
            let desired = try openAndValidateDesired(agent: agent, ownerNpub: ownerNpub, epoch: epoch, key: key)

            // Already applied this exact approval rev? Just republish if stale.
            if let existingState, !existingState.hasPendingLatch, existingState.appliedDesiredRev == agent.desiredRev, let localRecord {
                let engine = try await registry.engine(id: localRecord.id)
                try await finishActivation(agent, desired: desired, engine: engine)
                if reportedNeedsRepublish {
                    let reported = try await buildReportedPayload(
                        agentId: agent.agentId,
                        engine: engine,
                        appliedDesiredRev: existingState.appliedDesiredRev,
                        pendingDesiredRev: nil,
                        pendingReason: nil
                    )
                    try await publishReported(agent,
                        payload: reported,
                        agentNpub: engine.identity.npub,
                        state: .active,
                        epoch: epoch,
                        key: key
                    )
                    outcome.republishedReportedAgentIds.append(agent.agentId)
                }
                return
            }

            guard let prior = existingState, prior.pendingProposalId == proposalId,
                  prior.pendingDesiredRev == agent.desiredRev - 1, prior.pendingDesired == desired,
                  prior.pendingBytes == (try desiredBytes(agent, ownerNpub: ownerNpub, epoch: epoch, key: key)) else {
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }

            // Owner explicitly approved the exact pending proposal: provision or update locally and clear pending latch!
            try await applyAuthorizedDesired(
                agent: agent,
                desired: desired,
                localRecord: localRecord,
                epoch: epoch,
                key: key,
                outcome: &outcome
            )
            return

        case .standard(let tagState):
            // Validate tag/state agreement (state=removed tag required iff agent.state == .removed).
            if agent.state == .removed {
                guard tagState == .removed else {
                    outcome.ignoredAgentIds.append(agent.agentId)
                    return
                }
            } else if tagState == .removed {
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }
            let verifiedSigner: String
            do {
                verifiedSigner = try AgentControlCrypto.verifySlotProof(
                    agent.desiredSig,
                    envelope: agent.desiredEnc,
                    ownerNpub: ownerNpub,
                    slot: .desired,
                    subjectId: agent.agentId,
                    epoch: agent.desiredEnc.epoch,
                    rev: agent.desiredRev,
                    deviceNpub: deviceNpub,
                    desiredMode: proofMode,
                    expectedSignerNpub: agent.desiredSignerNpub
                )
            } catch {
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }

            guard let authority = resolveAuthority(
                signerNpub: verifiedSigner,
                ownerNpub: ownerNpub,
                deviceNpub: deviceNpub,
                policy: policy,
                now: now
            ) else {
                hostDB.log("warn", category: "control-plane", "Ignored desired update for \(agent.agentId) from unauthorized or expired signer \(verifiedSigner).")
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }


            // Explicit owner removal always permitted (delegates cannot remove).
            if agent.state == .removed {
                guard case .owner = authority else {
                    hostDB.log("warn", category: "control-plane", "Rejected delegate removal attempt for \(agent.agentId).")
                    outcome.ignoredAgentIds.append(agent.agentId)
                    return
                }
                var tombstone = AgentControlAppliedState(agentId: agent.agentId, localRecordId: localRecord?.id ?? "",
                    appliedDesiredRev: agent.desiredRev, appliedDesired: nil)
                tombstone.removed = true
                tombstone.eventId = agent.desiredSig.id
                tombstone.removalReportedEpoch = existingState?.removalReportedEpoch
                // Close spawn admission before committing removal, even if later cleanup fails.
                if let localRecord {
                    let removedEngine = try await registry.engine(id: localRecord.id)
                    try removedEngine.db.setSetting("control_plane_quarantine", value: "1")
                }
                try saveAppliedState(tombstone)
                if let localRecord {
                    let removedEngine = try await registry.engine(id: localRecord.id)
                    try await removedEngine.stop()
                    if localRecord.id != "primary" {
                        try await registry.remove(id: localRecord.id)
                    }
                }
                let reported = AgentControlReportedPayload(
                    agentId: agent.agentId,
                    agentNpub: agent.agentNpub,
                    appliedDesiredRev: agent.desiredRev,
                    pendingDesiredRev: nil,
                    pendingReason: nil,
                    connectionState: "stopped",
                    activeProviderMode: nil,
                    activeModelId: nil,
                    enrolledWorkspaces: [],
                    lastError: nil
                )
                if !confirmed || tombstone.removalReportedEpoch != epoch {
                    try await publishReported(agent,
                        payload: reported,
                        agentNpub: agent.agentNpub,
                        state: .removed,
                        epoch: epoch,
                        key: key
                    )
                    tombstone.removalReportedEpoch = epoch
                    try saveAppliedState(tombstone)
                }
                outcome.removedAgentIds.append(agent.agentId)
                return
            }

            let desired = try openAndValidateDesired(agent: agent, ownerNpub: ownerNpub, epoch: epoch, key: key)
            // Ordinary writes CANNOT clear an active pending latch (only purpose=approve + exact proposal_id can!).
            if let existingState, existingState.hasPendingLatch {
                if existingState.pendingDesiredRev == agent.desiredRev && existingState.pendingProposalId == agent.desiredSig.id {
                    // Same pending proposal still waiting for owner approval.
                    if reportedNeedsRepublish || agent.state != .pendingOwnerApproval {
                        let reason = existingState.pendingReason ?? "owner_approval_required"
                        let reported = try await buildPendingReportedPayload(
                            agentId: agent.agentId,
                            localRecord: localRecord,
                            appliedDesiredRev: existingState.appliedDesiredRev,
                            pendingDesiredRev: agent.desiredRev,
                            pendingReason: reason
                        )
                        try await publishReported(agent,
                            payload: reported,
                            agentNpub: reported.agentNpub,
                            state: .pendingOwnerApproval,
                            epoch: epoch,
                            key: key
                        )
                    }
                    outcome.pendingApprovalAgentIds.append(agent.agentId)
                    return
                }
                hostDB.log("warn", category: "control-plane", "Refused ordinary desired write while pending approval latch is active for \(agent.agentId).")
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }

            // Already applied at this exact rev with no pending latch?
            if let existingState, existingState.appliedDesiredRev == agent.desiredRev, let localRecord {
                guard agent.state == .active, permitsReplay(authority, existingState) else {
                    outcome.ignoredAgentIds.append(agent.agentId)
                    return
                }
                let engine = try await registry.engine(id: localRecord.id)
                try await finishActivation(agent, desired: desired, engine: engine)
                if reportedNeedsRepublish {
                    let reported = try await buildReportedPayload(
                        agentId: agent.agentId,
                        engine: engine,
                        appliedDesiredRev: existingState.appliedDesiredRev,
                        pendingDesiredRev: nil,
                        pendingReason: nil
                    )
                    try await publishReported(agent,
                        payload: reported,
                        agentNpub: engine.identity.npub,
                        state: .active,
                        epoch: epoch,
                        key: key
                    )
                    outcome.republishedReportedAgentIds.append(agent.agentId)
                }
                return
            }

            try await enforceAuthorityAndApply(
                agent: agent,
                desired: desired,
                authority: authority,
                originSigner: verifiedSigner,
                originId: agent.desiredSig.id,
                existingState: existingState,
                localRecord: localRecord,
                epoch: epoch,
                key: key,
                reportedNeedsRepublish: reportedNeedsRepublish,
                outcome: &outcome
            )
        }
    }

    private func desiredBytes(_ agent: AgentControlAgentRecord, ownerNpub: String, epoch: Int, key: Data) throws -> Data {
        let aad = try AgentControlAAD(ownerNpub: ownerNpub, epoch: epoch, slot: .desired,
                                      subjectId: agent.agentId, rev: agent.desiredRev)
        return try AgentControlCrypto.open(agent.desiredEnc, key: key, aad: aad)
    }

    private func openAndValidateDesired(
        agent: AgentControlAgentRecord,
        ownerNpub: String,
        epoch: Int,
        key: Data
    ) throws -> AgentControlDesiredPayload {
        let aad = try AgentControlAAD(
            ownerNpub: ownerNpub,
            epoch: epoch,
            slot: .desired,
            subjectId: agent.agentId,
            rev: agent.desiredRev
        )
        let plain = try AgentControlCrypto.open(agent.desiredEnc, key: key, aad: aad)
        let desired = try JSONDecoder().decode(AgentControlDesiredPayload.self, from: plain)
        try AgentControlValidation.validateDesired(desired, expectedAgentId: agent.agentId)
        return desired
    }

    private func enforceAuthorityAndApply(
        agent: AgentControlAgentRecord,
        desired: AgentControlDesiredPayload,
        authority: SignerAuthority,
        originSigner: String,
        originId: String,
        existingState: AgentControlAppliedState?,
        localRecord: LocalAgentRecord?,
        epoch: Int,
        key: Data,
        reportedNeedsRepublish: Bool,
        outcome: inout AgentControlReconcileOutcome
    ) async throws {
        // New agent (not provisioned locally yet) or adopted agent awaiting first diverged config apply.
        if localRecord == nil || (existingState?.appliedDesiredRev ?? 0) == 0 {
            switch authority {
            case .owner:
                if agent.state == .pendingOwnerApproval {
                    try await latchPending(
                        agent: agent,
                        desired: desired,
                        originSigner: originSigner,
                        originId: originId,
                        localRecord: localRecord,
                        existingState: existingState,
                        reason: "owner_approval_required_create",
                        epoch: epoch,
                        key: key,
                        reportedNeedsRepublish: reportedNeedsRepublish,
                        outcome: &outcome
                    )
                    return
                }
                try await applyAuthorizedDesired(agent: agent, desired: desired, localRecord: localRecord, epoch: epoch, key: key, outcome: &outcome)

            case .delegate(let rule):
                guard rule.hasScope(.createAgent) else {
                    hostDB.log("warn", category: "control-plane", "Delegate \(rule.npub) lacks create_agent scope for \(agent.agentId).")
                    outcome.ignoredAgentIds.append(agent.agentId)
                    return
                }
                if !rule.allowHostEscalation || agent.state == .pendingOwnerApproval {
                    try await latchPending(
                        agent: agent,
                        desired: desired,
                        originSigner: originSigner,
                        originId: originId,
                        localRecord: localRecord,
                        existingState: existingState,
                        reason: "owner_approval_required_create",
                        epoch: epoch,
                        key: key,
                        reportedNeedsRepublish: reportedNeedsRepublish,
                        outcome: &outcome
                    )
                } else {
                    try await applyAuthorizedDesired(agent: agent, desired: desired, localRecord: localRecord, requiredScope: .createAgent, requiresEscalation: true, epoch: epoch, key: key, outcome: &outcome)
                }
            }
            return
        }

        // Existing local agent.
        let record = localRecord!
        let engine = try await registry.engine(id: record.id)
        switch authority {
        case .owner:
            if agent.state == .pendingOwnerApproval {
                try await latchPending(
                    agent: agent,
                    desired: desired,
                    originSigner: originSigner,
                    originId: originId,
                    localRecord: record,
                    existingState: existingState,
                    reason: "owner_approval_required_escalation",
                    epoch: epoch,
                    key: key,
                    reportedNeedsRepublish: reportedNeedsRepublish,
                    outcome: &outcome
                )
                return
            }
            try await applyAuthorizedDesired(agent: agent, desired: desired, localRecord: record, epoch: epoch, key: key, outcome: &outcome)

        case .delegate(let rule):
            guard rule.hasScope(.configure) else {
                hostDB.log("warn", category: "control-plane", "Delegate \(rule.npub) lacks configure scope for \(agent.agentId).")
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }
            let baseline = try await resolveBaseline(
                agentId: agent.agentId,
                record: record,
                engine: engine
            )
            let escalates = AgentControlValidation.expandsAccess(applied: baseline, next: desired)
            if (escalates && !rule.allowHostEscalation) || agent.state == .pendingOwnerApproval {
                try await latchPending(
                    agent: agent,
                    desired: desired,
                    originSigner: originSigner,
                    originId: originId,
                    localRecord: record,
                    existingState: existingState,
                    reason: "owner_approval_required_escalation",
                    epoch: epoch,
                    key: key,
                    reportedNeedsRepublish: reportedNeedsRepublish,
                    outcome: &outcome
                )
            } else {
                try await applyAuthorizedDesired(agent: agent, desired: desired, localRecord: record, requiredScope: .configure, requiresEscalation: escalates, epoch: epoch, key: key, outcome: &outcome)
            }
        }
    }

    private func latchPending(
        agent: AgentControlAgentRecord,
        desired: AgentControlDesiredPayload,
        originSigner: String,
        originId: String,
        localRecord: LocalAgentRecord?,
        existingState: AgentControlAppliedState?,
        reason: String,
        epoch: Int,
        key: Data,
        reportedNeedsRepublish: Bool,
        outcome: inout AgentControlReconcileOutcome
    ) async throws {
        var pendingState = AgentControlAppliedState(
            agentId: agent.agentId,
            localRecordId: existingState?.localRecordId ?? localRecord?.id ?? "",
            appliedDesiredRev: existingState?.appliedDesiredRev ?? 0,
            appliedDesired: existingState?.appliedDesired,
            pendingProposalId: agent.desiredSig.id,
            pendingOriginId: originId,
            pendingOriginSigner: originSigner,
            pendingDesiredRev: agent.desiredRev,
            pendingReason: reason,
            pendingDesired: desired
        )
        pendingState.pendingBytes = try desiredBytes(agent, ownerNpub: client.pairing.ownerNpub, epoch: epoch, key: key)
        try saveAppliedState(pendingState)
        let alreadyReported = agent.state == .pendingOwnerApproval
            && !reportedNeedsRepublish
            && existingState?.pendingProposalId == agent.desiredSig.id
            && existingState?.pendingDesiredRev == agent.desiredRev
        if !alreadyReported {
            let appliedRev = existingState?.appliedDesiredRev ?? 0
            let reported = try await buildPendingReportedPayload(
                agentId: agent.agentId,
                localRecord: localRecord,
                appliedDesiredRev: appliedRev,
                pendingDesiredRev: agent.desiredRev,
                pendingReason: reason
            )
            try await publishReported(agent,
                payload: reported,
                agentNpub: reported.agentNpub,
                state: .pendingOwnerApproval,
                epoch: epoch,
                key: key
            )
        }
        outcome.pendingApprovalAgentIds.append(agent.agentId)
    }

    private func applyAuthorizedDesired(
        agent: AgentControlAgentRecord,
        desired: AgentControlDesiredPayload,
        localRecord: LocalAgentRecord?,
        requiredScope: AgentControlDelegateScope? = nil,
        requiresEscalation: Bool = false,
        epoch: Int,
        key: Data,
        outcome: inout AgentControlReconcileOutcome
    ) async throws {
        try await client.requireAccess()
        let targetId: String
        let baseFolder: String?
        if let localRecord {
            targetId = localRecord.id
            baseFolder = localRecord.baseFolder
        } else {
            let summary = try await registry.create(
                id: agent.agentId,
                name: desired.name,
                baseFolder: desired.workingFolder.flatMap { $0.isEmpty ? nil : $0 },
                remote: nil,
                provisioning: .init(scope: SHA256Hex.of(appliedStateKey(agent.agentId)),
                                    event: agent.desiredSig.id, revision: agent.desiredRev)
            )
            targetId = summary.id
            baseFolder = summary.baseFolder
        }
        let engine = try await registry.engine(id: targetId)
        try await client.requireAccess()
        let prior = try loadAppliedState(agentId: agent.agentId)
        // A new identity cannot enroll until its owner grants membership.
        // Keep this receipt distinct from confirmation of an applied event.
        let provisioning = agent.desiredRev >= 1 && agent.state == .active
            && agent.desiredSignerNpub == client.pairing.ownerNpub
            && agent.desiredOriginSig == nil && agent.desiredResealedByNpub == nil
            && (localRecord == nil || localRecord?.provisioning != nil)
            && (prior?.appliedDesiredRev ?? 0) == 0 && !desired.workspaces.isEmpty
        var reportRevision = agent.reportedRev
        if provisioning {
            guard agent.agentNpub == nil || agent.agentNpub == engine.identity.npub,
                  try engine.db.getSetting("control_plane_quarantine") == "1" else {
                outcome.ignoredAgentIds.append(agent.agentId)
                return
            }
            // Only a direct owner edit may advance an interrupted creation.
            if agent.desiredRev > 1 {
                guard prior == nil, requiredScope == nil,
                      case .standard = try AgentControlCrypto.parseDesiredProofMode(from: agent.desiredSig)
                else { throw ReportFailure() }
            }
            // Only the report stays at revision one. A committed PUT
            // can outlive its response or the local receipt.
            let receipt = "membership-v2:\(epoch):\(agent.desiredSig.id):1"
            var pending = AgentControlReportedPayload(
                agentId: agent.agentId, agentNpub: engine.identity.npub,
                appliedDesiredRev: 0, pendingDesiredRev: agent.desiredRev,
                pendingDesiredSigId: agent.desiredSig.id,
                pendingReason: "workspace_membership_required", connectionState: "stopped",
                activeProviderMode: nil, activeModelId: nil, enrolledWorkspaces: [], lastError: nil
            )
            if reportRevision == 0, agent.agentNpub == nil,
               agent.reportedEnc == nil, agent.reportedSig == nil {
                if let old = localRecord?.provisioning, old.revision < agent.desiredRev {
                    try await registry.advanceProvisioning(id: targetId, from: old,
                        event: agent.desiredSig.id, revision: agent.desiredRev)
                }
                try await publishReported(agent, payload: pending, agentNpub: engine.identity.npub,
                                          state: .active, epoch: epoch, key: key, receipt: receipt)
                reportRevision = 1
            } else {
                let owner = client.pairing.ownerNpub
                let device = client.deviceIdentity.npub
                guard reportRevision == 1, !agent.isReportedStale,
                      agent.agentNpub == pending.agentNpub, agent.deviceNpub == device,
                      let enc = agent.reportedEnc, let sig = agent.reportedSig,
                      (try? AgentControlCrypto.verifySlotProof(
                        sig, envelope: enc, ownerNpub: owner, slot: .reported,
                        subjectId: agent.agentId, epoch: epoch, rev: 1,
                        deviceNpub: device, expectedSignerNpub: device
                      )) == device else { throw ReportFailure() }
                let aad = try AgentControlAAD(ownerNpub: owner, epoch: epoch, slot: .reported,
                                              subjectId: agent.agentId, rev: 1)
                guard let plain = try? AgentControlCrypto.open(enc, key: key, aad: aad),
                      let stored = try? JSONDecoder().decode(AgentControlReportedPayload.self, from: plain)
                else { throw ReportFailure() }
                pending.updatedAt = stored.updatedAt
                guard stored == pending else { throw ReportFailure() }
                let setting = reportKey(agent.agentId)
                if try hostDB.getSetting(setting) != receipt {
                    try hostDB.setSetting(setting, value: receipt)
                }
            }
        }
        let preserveTimer = prior?.appliedDesired?.internetMode == desired.internetMode
            && ["24h", "7d"].contains(desired.internetMode) && prior?.hasPendingLatch != true
        let generation: String
        if provisioning {
            guard let binding = await registry.record(id: targetId)?.provisioning,
                  binding.revision == agent.desiredRev, binding.event == agent.desiredSig.id else { throw CancellationError() }
            // Older creation records started with a fresh database. A later Stop
            // must never become the baseline on upgrade, retry or restart.
            generation = binding.stopGeneration ?? ""
        } else if (prior?.appliedDesiredRev ?? 0) == 0,
                  let binding = localRecord?.provisioning {
            // Resuming creation without a membership receipt still respects the original Stop baseline.
            generation = binding.stopGeneration ?? ""
        } else {
            generation = try engine.db.getSetting("control_plane_stop_generation") ?? ""
        }
        do {
            try await applyDesired(desired, to: engine, baseFolder: baseFolder,
                                   preserveTimer: preserveTimer, provisioning: provisioning)
        } catch {
            // Membership changes need not emit a control-plane event. Re-fetch
            // and reauthorize with the sync loop's bounded exponential backoff.
            if provisioning { outcome.needsReportRetry = true }
            throw error
        }
        var nextApplied = AgentControlAppliedState(
            agentId: agent.agentId,
            localRecordId: targetId,
            appliedDesiredRev: agent.desiredRev,
            appliedDesired: desired
        )
        nextApplied.eventId = agent.desiredSig.id
        nextApplied.activationStopGeneration = desired.desiredState == "enabled" ? generation : nil
        nextApplied.requiredScope = requiredScope
        nextApplied.requiresEscalation = requiresEscalation
        try await client.requireAccess()
        try saveAppliedState(nextApplied)
        try await finishActivation(agent, desired: desired, engine: engine)
        let reported = try await buildReportedPayload(
            agentId: agent.agentId,
            engine: engine,
            appliedDesiredRev: agent.desiredRev,
            pendingDesiredRev: nil,
            pendingReason: nil
        )
        try await publishReported(agent,
            payload: reported,
            agentNpub: engine.identity.npub,
            state: .active,
            epoch: epoch,
            key: key, expectedRevision: reportRevision
        )
        outcome.appliedAgentIds.append(agent.agentId)
    }

    // MARK: - Applying Desired Config to LocalAgentHostEngine

    private func applyDesired(
        _ desired: AgentControlDesiredPayload,
        to engine: LocalAgentHostEngine,
        baseFolder: String?,
        preserveTimer: Bool, provisioning: Bool
    ) async throws {
        try engine.db.setSetting("control_plane_name", value: desired.name)
        try engine.db.setSetting("control_plane_display_name", value: desired.displayName ?? desired.name)
        try engine.db.setSetting("control_plane_about", value: desired.about ?? "")
        try engine.db.setSetting("control_plane_avatar_url", value: desired.avatarURL ?? "")
        try engine.db.setSetting("control_plane_instructions", value: desired.instructions)

        var provider = try engine.db.providerConfig()
        if let mode = ProviderMode(rawValue: desired.providerMode), provider.mode != mode {
            provider = provider.switching(to: mode)
        }
        if let cliRaw = desired.cliKind, !cliRaw.isEmpty, let mapped = Self.mapCLIKind(cliRaw) {
            provider.cliKind = mapped
        }
        if let modelId = desired.modelId, !modelId.isEmpty {
            provider.modelId = modelId
        }
        try await engine.setProviderConfig(provider)

        let existingGrants = try engine.db.folderGrants()
        let existingByCanonical = Dictionary(existingGrants.map { ($0.canonicalPath, $0) }, uniquingKeysWith: { a, _ in a })
        var nextGrants: [FolderGrant] = []
        var seenCanonical = Set<String>()
        for spec in desired.hostFolders {
            guard let canonical = AgentControlValidation.canonicalFolderPath(spec.path),
                  let mode = FolderAccessMode(rawValue: spec.mode) else { continue }
            let resolvedCanonical = canonicalFilesystemPath(canonical)
            if let prior = existingByCanonical[resolvedCanonical], prior.mode == mode {
                nextGrants.append(prior)
            } else {
                nextGrants.append(FolderGrant(path: canonical, mode: mode))
            }
            seenCanonical.insert(resolvedCanonical)
        }
        if let baseFolder {
            let baseCanonical = canonicalFilesystemPath(baseFolder)
            if !seenCanonical.contains(baseCanonical), let prior = existingByCanonical[baseCanonical] {
                nextGrants.insert(prior, at: 0)
            }
        }
        try await engine.setFolderGrants(nextGrants)

        let mappedInternet: InternetPermissionMode? = desired.internetMode == "on"
            ? .always : InternetPermissionMode(rawValue: desired.internetMode)
        if let mode = mappedInternet, !preserveTimer {
            let current = try engine.db.internetGrant()
            let currentEffective: InternetPermissionMode = current.isCurrentlyAllowed() ? current.mode : .off
            if currentEffective != mode {
                if mode == .off {
                    _ = try await engine.revokeInternetPermission()
                } else {
                    _ = try await engine.setInternetPermission(mode)
                }
            }
        }

        let currentBindings = try engine.db.listBindings()
        var currentByKey: [String: WorkspaceEnrollmentBinding] = [:]
        for binding in currentBindings {
            let normalized = AgentControlValidation.normalizedOrigin(binding.origin) ?? binding.origin
            currentByKey["\(normalized)|\(binding.workspaceId)"] = binding
        }
        var desiredKeys = Set<String>()
        for ws in desired.workspaces {
            guard let normalized = AgentControlValidation.normalizedOrigin(ws.origin) else { continue }
            let key = "\(normalized)|\(ws.workspaceId)"
            desiredKeys.insert(key)
            if var existing = currentByKey[key] {
                // A previous attempt may have enrolled only part of the selection.
                if provisioning { _ = try await engine.nstackClient.verifyMembership(binding: existing) }
                existing.trustedAuthors = ws.trustedAuthors
                existing.allowedApps = ws.allowedApps
                existing.enabled = true
                try engine.db.saveBinding(existing)
            } else {
                let newBinding = WorkspaceEnrollmentBinding(
                    origin: normalized,
                    workspaceId: ws.workspaceId,
                    appNpub: "",
                    agentNpub: engine.identity.npub,
                    trustedAuthors: ws.trustedAuthors,
                    allowedApps: ws.allowedApps,
                    enabled: true
                )
                _ = try await enrollWorkspace(engine, newBinding)
            }
        }
        for (key, existing) in currentByKey where !desiredKeys.contains(key) {
            try await engine.revokeWorkspaceEnrollment(bindingId: existing.id)
        }
    }

    private func resolveBaseline(
        agentId: String,
        record: LocalAgentRecord,
        engine: LocalAgentHostEngine
    ) async throws -> AgentControlDesiredPayload {
        try await Self.buildBaseline(agentId: agentId, record: record, engine: engine)
    }

    public static func buildBaseline(
        agentId: String,
        record: LocalAgentRecord,
        engine: LocalAgentHostEngine
    ) async throws -> AgentControlDesiredPayload {
        let profile = try await engine.savedProfile()
        let provider = try engine.db.providerConfig()
        let grants = try engine.db.folderGrants()
        let internet = try engine.db.internetGrant()
        let bindings = try engine.db.listBindings().filter(\.enabled)
        let effectiveInternet: String = internet.isCurrentlyAllowed() ? internet.mode.rawValue : "off"

        func cleanText(_ raw: String?, maxLength: Int? = nil) -> String? {
            guard let raw else { return nil }
            let filtered = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !filtered.isEmpty, !AgentControlValidation.containsCredentialLeak(filtered) else { return nil }
            if let maxLength, filtered.count > maxLength {
                return String(filtered.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return filtered
        }

        let storedName = try engine.db.getSetting("control_plane_name")
        let storedDisplay = try engine.db.getSetting("control_plane_display_name")
        let storedAbout = try engine.db.getSetting("control_plane_about")
        let storedAvatar = try engine.db.getSetting("control_plane_avatar_url")

        let name = cleanText(storedName, maxLength: 80)
            ?? cleanText(profile?.displayName, maxLength: 80)
            ?? cleanText(profile?.name, maxLength: 80)
            ?? cleanText(record.name, maxLength: 80)
            ?? "Mac agent"
        let displayName = cleanText(storedDisplay, maxLength: 80)
            ?? cleanText(profile?.displayName, maxLength: 80)
            ?? name
        let about = cleanText(storedAbout) ?? cleanText(profile?.about)
        let candidateAvatar = [storedAvatar, profile?.picture]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let avatarURL: String? = candidateAvatar.flatMap { raw in
            guard let comps = URLComponents(string: raw),
                  comps.scheme?.lowercased() == "https",
                  comps.host?.isEmpty == false,
                  comps.user == nil, comps.password == nil, comps.fragment == nil else { return nil }
            return raw
        }

        var seenFolders = Set<String>()
        var hostFolders: [AgentControlFolderSpec] = []
        for grant in grants {
            guard let canonical = AgentControlValidation.canonicalFolderPath(grant.path),
                  seenFolders.insert(canonical).inserted else { continue }
            hostFolders.append(AgentControlFolderSpec(path: canonical, mode: grant.mode.rawValue))
        }

        var seenWorkspaces = Set<String>()
        var workspaces: [AgentControlWorkspaceSpec] = []
        for binding in bindings {
            guard let origin = AgentControlValidation.normalizedOrigin(binding.origin),
                  AgentControlCrypto.isLowercaseUUID(binding.workspaceId),
                  seenWorkspaces.insert("\(origin)|\(binding.workspaceId)").inserted else { continue }
            var seenAuthors = Set<String>()
            let authors = binding.trustedAuthors.filter {
                AgentControlBech32.isValidLowercaseNpub($0) && seenAuthors.insert($0).inserted
            }
            var seenApps = Set<String>()
            let apps = binding.allowedApps.filter {
                ($0 == "*" || AgentControlBech32.isValidLowercaseNpub($0)) && seenApps.insert($0).inserted
            }
            workspaces.append(AgentControlWorkspaceSpec(
                origin: origin,
                workspaceId: binding.workspaceId,
                trustedAuthors: authors,
                allowUnmentionedDM: true,
                allowedApps: apps
            ))
        }

        let workingFolder = record.baseFolder.flatMap(AgentControlValidation.canonicalFolderPath)
        return AgentControlDesiredPayload(
            agentId: agentId,
            name: name,
            displayName: displayName,
            about: about,
            avatarURL: avatarURL,
            instructions: try engine.db.getSetting("control_plane_instructions") ?? "",
            desiredState: (try engine.db.desiredState()).rawValue,
            providerMode: provider.mode.rawValue,
            cliKind: provider.cliKind?.rawValue,
            modelId: provider.modelId,
            workingFolder: workingFolder,
            hostFolders: hostFolders,
            internetMode: effectiveInternet,
            workspaces: workspaces
        )
    }

    private func buildPendingReportedPayload(
        agentId: String,
        localRecord: LocalAgentRecord?,
        appliedDesiredRev: Int64,
        pendingDesiredRev: Int64,
        pendingReason: String
    ) async throws -> AgentControlReportedPayload {
        if let localRecord {
            let engine = try await registry.engine(id: localRecord.id)
            return try await buildReportedPayload(
                agentId: agentId,
                engine: engine,
                appliedDesiredRev: appliedDesiredRev,
                pendingDesiredRev: pendingDesiredRev,
                pendingReason: pendingReason
            )
        }
        return AgentControlReportedPayload(
            agentId: agentId,
            agentNpub: nil,
            appliedDesiredRev: appliedDesiredRev,
            pendingDesiredRev: pendingDesiredRev,
            pendingReason: pendingReason,
            connectionState: "stopped",
            activeProviderMode: nil,
            activeModelId: nil,
            enrolledWorkspaces: [],
            lastError: nil
        )
    }

    private func buildReportedPayload(
        agentId: String,
        engine: LocalAgentHostEngine,
        appliedDesiredRev: Int64,
        pendingDesiredRev: Int64?,
        pendingReason: String?
    ) async throws -> AgentControlReportedPayload {
        let health = try await engine.healthSnapshot()
        let workspaces = try engine.db.listBindings().filter(\.enabled).map(\.workspaceId)
        return AgentControlReportedPayload(
            agentId: agentId,
            agentNpub: engine.identity.npub,
            appliedDesiredRev: appliedDesiredRev,
            pendingDesiredRev: pendingDesiredRev,
            pendingReason: pendingReason,
            connectionState: health.connectionState.rawValue,
            activeProviderMode: health.providerMode.rawValue,
            activeModelId: health.modelId,
            enrolledWorkspaces: workspaces,
            lastError: health.lastError
        )
    }

    private func buildDeviceMetadata() async -> AgentControlDeviceMetadata {
        let device = await registry.deviceIdentity()
        let installedCLIs = BYOCLIKind.allCases.filter { CLISDKAdapter.discoverExecutable(for: $0, overridePath: nil) != nil }.map(\.rawValue)
        return AgentControlDeviceMetadata(
            name: device.name,
            platform: "macos",
            hostVersion: LocalAgentHostEngine.hostVersion,
            capabilities: .init(
                clis: installedCLIs,
                providers: ProviderMode.allCases.map(\.rawValue),
                models: []
            ),
            online: true
        )
    }

    private static func mapCLIKind(_ raw: String) -> BYOCLIKind? {
        if let exact = BYOCLIKind(rawValue: raw) { return exact }
        switch raw.lowercased() {
        case "claude": return .claudeCode
        case "agy": return .antigravity
        default: return nil
        }
    }

    // MARK: - Durable Applied State in Host SQLite

    private struct ReportFailure: Error {}

    static func appliedStateKey(origin: String, ownerNpub: String, deviceNpub: String, agentId: String) -> String {
        "control_plane_applied:\(origin):\(ownerNpub):\(deviceNpub):\(agentId)"
    }

    static func reportConfirmationKey(origin: String, ownerNpub: String, deviceNpub: String, agentId: String) -> String {
        appliedStateKey(origin: origin, ownerNpub: ownerNpub, deviceNpub: deviceNpub, agentId: agentId) + ":reported_event"
    }

    private func reportKey(_ id: String) -> String {
        Self.reportConfirmationKey(
            origin: client.pairing.origin,
            ownerNpub: client.pairing.ownerNpub,
            deviceNpub: client.deviceIdentity.npub,
            agentId: id
        )
    }

    private func publishReported(_ agent: AgentControlAgentRecord, payload: AgentControlReportedPayload,
                                 agentNpub: String?, state: AgentControlAgentState, epoch: Int, key: Data,
                                 expectedRevision: Int64? = nil, receipt: String? = nil) async throws {
        // A same-epoch envelope can describe an earlier desired event. Except for
        // verified creation reports above, confirmation requires a successful PUT.
        // Delivery is at least once: a lost response after commit requires a
        // fresh snapshot and another CAS at its reported revision. Activation
        // has already been consumed and must not run again for that retry.
        let confirmation = reportKey(agent.agentId)
        do {
            try hostDB.setSetting(confirmation, value: "")
            try await client.publishReported(agentId: agent.agentId, expectedReportedRev: expectedRevision ?? agent.reportedRev,
                                             payload: payload, agentNpub: agentNpub, state: state, epoch: epoch, key: key)
            try hostDB.setSetting(confirmation, value: receipt ?? agent.desiredSig.id)
        } catch let error as AgentControlHostError {
            if case .accessRevoked = error { throw error }
            throw ReportFailure()
        } catch {
            throw ReportFailure()
        }
    }

    private func appliedStateKey(_ agentId: String) -> String {
        Self.appliedStateKey(
            origin: client.pairing.origin,
            ownerNpub: client.pairing.ownerNpub,
            deviceNpub: client.deviceIdentity.npub,
            agentId: agentId
        )
    }

    public func loadAppliedState(agentId: String) throws -> AgentControlAppliedState? {
        guard let raw = try hostDB.getSetting(appliedStateKey(agentId)), !raw.isEmpty else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AgentControlAppliedState.self, from: Data(raw.utf8))
    }

    private func saveAppliedState(_ state: AgentControlAppliedState) throws {
        try hostDB.saveJSON(state, key: appliedStateKey(state.agentId))
    }

    private func permitsReplay(_ authority: SignerAuthority, _ state: AgentControlAppliedState) -> Bool {
        guard case .delegate(let rule) = authority else { return true }
        guard let scope = state.requiredScope else { return false }
        return rule.hasScope(scope) && (state.requiresEscalation != true || rule.allowHostEscalation)
    }

    private func finishActivation(_ agent: AgentControlAgentRecord, desired: AgentControlDesiredPayload,
                                  engine: LocalAgentHostEngine) async throws {
        try await client.requireAccess()
        let key = appliedStateKey(agent.agentId)
        guard let raw = try hostDB.getSetting(key),
              var state = try loadAppliedState(agentId: agent.agentId),
              state.eventId == agent.desiredSig.id, state.appliedDesiredRev == agent.desiredRev,
              state.appliedDesired == desired, !state.hasPendingLatch, state.removed != true else {
            throw CancellationError()
        }
        let started = try await engine.finishVerifiedActivation(enabled: desired.desiredState == "enabled",
            stopGeneration: state.activationStopGeneration) { [hostDB] in
                try hostDB.getSetting(key) == raw
            }
        try await client.requireAccess()
        // A manual stop invalidates this generation permanently. Never turn
        // an unstarted enable into a successful report on the next snapshot.
        guard started, try hostDB.getSetting(key) == raw else { throw CancellationError() }
        if state.activationStopGeneration != nil {
            state.activationStopGeneration = nil
            try saveAppliedState(state)
        }
    }
}

private extension ProviderMode {
    static var allCases: [ProviderMode] {
        [.byoCLISDK, .byoOpenRouter, .byoNumes, .managedTinfoil]
    }
}
