import AmbulandoSyncCrypto
import AmbulandoCore
import AmbulandoLocalAgent
import SwiftUI
#if DEBUG
import os
#endif

extension AppModel {
    var agentAccount: String? {
        guard isUnlocked, let connection, identity.npub == connection.signerNpub else { return nil }
        return connection.origin + "/" + connection.signerNpub
    }
}

/// Account agents for the selected NStack origin and account.
///
/// Legacy slots provide roster discovery and separate spending records.
/// Only owner-signed v3 events reach the helper for remote edits.
@MainActor @Observable
final class MacAccountAgents {
    private(set) var account: String?
    private(set) var legacy = AgentMailbox.State()
    private(set) var current = AgentMailbox.State()
    /// A v2 read or cache exists for this partition. Without it no edit is offered.
    private(set) var currentKnown = false
    private(set) var entries = [OwnedAgentEntry]()
    private(set) var localHosts = [String: String]()
    private(set) var linked = [String: String]()
    private(set) var unbound = [String: String]()
    private(set) var unavailable = false
    enum Verification: Equatable {
        case checking, unavailable, failed, verified
    }
    private(set) var verification = Verification.checking
    private var legacyBox: AgentMailbox?
    private var currentBox: AgentMailbox?
    private var generation = UUID()
    private var spendingCache: (scope: String, date: Date, account: ManagedRelayAccount, history: Data)?
    private weak var spendingModel: AppModel?
    let numes = MacRouterAccount(numes: true)
    let router = MacRouterAccount()
    private var refreshRequested = false

    struct Boxes {
        let legacy: AgentMailbox
        let current: AgentMailbox
    }

    private(set) var signedProfiles = [String: SignedAgentProfile]()
    private(set) var desiredProfiles = [String: SignedAgentProfile]()
    private(set) var blocked = [String: SignedAgentProfile]()
    private(set) var expired = Set<String>()
    private(set) var waiting = Set<String>()
    private var homeClients = [String: LocalAgentHostClient]()
    private(set) var localChanges = Set<String>()
    private(set) var managementError = false

    private func refreshManagement(_ box: AgentMailbox, connection: ConnectionRecord, owner: String,
                                   locals: [(LocalAgentSummary, LocalAgentHostClient, String, AgentSettings)],
                                   heartbeat: Bool, cachedOnly: Bool = false, active: () -> Bool) async throws {
        guard let model = spendingModel else { return }
        let scopes = model.enabledWorkspaceEntries.filter { $0.connection.id == connection.id }.map(\.boundary)
        let targets = entries.flatMap { entry in
            scopes.map { scope in
                SignedAgentProfile.Target(origin: connection.origin, owner: owner, host: entry.snapshot.host,
                    agent: entry.agent, workspace: scope.workspaceId, app: scope.appNpub)
            }
        }
        let permitted = signedProfiles.filter { targets.contains($0.value.target) }
        if permitted.count != signedProfiles.count { signedProfiles = permitted }
        let records: [String: AgentMailbox.ManagementRecord]
        var failed = false
        if cachedOnly { records = try await box.cachedManagement(targets: targets) }
        else {
            let result = try await box.syncManagement(targets: targets)
            records = result.records
            failed = result.deliveryFailed
        }
        guard active() else { return }
        for entry in entries where entry.hosts.count == 1 {
            for controls in [false, true] {
                do {
                    let key = controls ? "runtime-" + entry.agent : entry.agent
                    let snapshot = records[controls ? "r_" + entry.snapshot.id.dropFirst(2) : entry.snapshot.id]?.value
                    let slot = controls ? "c_" + String(entry.snapshot.profileKey.dropFirst(2)) : entry.snapshot.profileKey
                    let queued = records["queued-" + slot]
                    let edit = queued ?? records[slot]
                    let conflict = records["blocked-" + slot]?.value
                    if blocked[key] != conflict { blocked[key] = conflict }
                    let tooOld = edit.map { !$0.value.durable && $0.event.created_at < Int(Date().timeIntervalSince1970) - (controls ? 180 : 86400) } == true
                    if tooOld && edit?.value.request != snapshot?.request {
                        expired.insert(key)
                        waiting.remove(key)
                    } else { expired.remove(key) }
                    if let snapshot {
                        if localChanges.contains(key), signedProfiles[key]?.base == snapshot.base { localChanges.remove(key) }
                        if let previous = signedProfiles[key], snapshot.revision < previous.revision { throw SignedAgentProfile.Failure.invalid }
                        if !localChanges.contains(key), signedProfiles[key] != snapshot { signedProfiles[key] = snapshot }
                        if desiredProfiles[key] != edit?.value { desiredProfiles[key] = edit?.value }
                        if edit?.value.request == snapshot.request { waiting.remove(key) }
                    }
                    // Never apply a cached or unsent draft on the host, and stop legacy mailbox shuttling
                    // once an agent has been adopted into the encrypted control plane.
                    guard !cachedOnly, queued == nil, let local = locals.first(where: { $0.0.controlPlaneAgentId == nil && $0.2 == entry.agent && AmbulandoCore.SHA256Hex.of($0.0.deviceId) == entry.snapshot.host }),
                          snapshot?.revision != UInt64.max else { continue }
                    let pending = edit.flatMap { tooOld || $0.value.request == snapshot?.request ? nil : $0 }
                    guard pending != nil || localChanges.contains(key) || heartbeat || snapshot == nil || (!controls && snapshot?.base != local.3.base) else { continue }
                    let state = try await local.1.state()
                    guard active(), let target = targets.first(where: { candidate in
                        candidate.agent == entry.agent && (pending?.value.target ?? snapshot?.target ?? candidate) == candidate &&
                        state.bindings.contains { $0.enabled && $0.workspaceId == candidate.workspace && $0.appNpub == candidate.app &&
                            $0.origin == candidate.origin && $0.trustedAuthors.first == connection.signerNpub }
                    }) else { continue }
                    var verifiedMember: String?
                    if let pending {
                        // Query the installation's own workspace client. Never take membership from a mailbox record.
                        guard let enabled = model.enabledWorkspaceEntries.first(where: {
                            $0.connection.id == connection.id && $0.boundary.workspaceId == target.workspace &&
                            $0.boundary.appNpub == target.app && $0.workspace.ownerNpub == connection.signerNpub
                            && $0.boundary.origin == target.origin && $0.boundary.signerNpub == connection.signerNpub
                        }), let runtime = enabled.runtime else { throw IdentityError.locked }
                        // Generic workspaces have no typed Inbox. Use the same live membership API
                        // over the installation's workspace-scoped transport for both workspace types.
                        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin(target.origin),
                            transport: runtime.sync.transport, signer: runtime.sync.identity))
                        let rows = try await api.members(workspaceId: target.workspace, appNpub: target.app)
                        guard rows.allSatisfy({ $0.workspaceId == target.workspace }) else { throw IdentityError.locked }
                        let members = Set(rows.map(\.npub))
                        guard active(), enabled.enabled, enabled.runtime === runtime,
                              members.contains(connection.signerNpub), members.contains(local.0.agentNpub) else { throw IdentityError.locked }
                        if controls && pending.value.name == "addAuthor", pending.value.displayName.components(separatedBy: ",").allSatisfy({ members.contains($0) }) {
                            verifiedMember = pending.value.displayName
                        }
                    }
                    let destination = model.enabledWorkspaceEntries.first {
                        $0.connection.id == connection.id && $0.boundary.origin == target.origin &&
                        $0.boundary.appNpub == target.app && $0.boundary.signerNpub == connection.signerNpub &&
                        $0.boundary.workspaceId == pending?.value.displayName && $0.boundary.workspaceId != target.workspace &&
                        $0.workspace.ownerNpub == connection.signerNpub && $0.runtime != nil
                    }
                    if controls, let pending, ["enrolWorkspace", "revokeWorkspace"].contains(pending.value.name) {
                        verifiedMember = destination?.boundary.workspaceId
                    }
                    let revision = (snapshot?.revision ?? 0) + 1
                    let event = try pending.map { try JSONDecoder().decode(AmbulandoLocalAgent.NostrEvent.self, from: JSONEncoder().encode($0.event)) }
                    let command = ManagementCommand(workspace: target.workspace, app: target.app, snapshotRevision: revision,
                                                    editRevision: pending?.value.revision ?? 0, event: event, controls: controls, verifiedMember: verifiedMember)
                    let proof: AmbulandoLocalAgent.NostrEvent
                    do {
                        if controls, let pending, pending.value.name == "provider",
                           let mode = ProviderMode(rawValue: pending.value.displayName),
                           mode == .byoNumes || mode == .byoOpenRouter, mode != local.0.providerMode {
                            let account = mode == .byoNumes ? numes : router
                            try await account.prepareSwitch(.init(client: local.1, owner: owner, origin: target.origin,
                                                                  agent: target.agent, numes: mode == .byoNumes), active: active)
                        }
                        let response = try await local.1.management(command)
                        if controls, let pending, let event, let destination,
                           ["enrolWorkspace", "revokeWorkspace"].contains(pending.value.name),
                           response.pubkey == target.agent, AmbulandoLocalAgent.NostrSerialization.verify(response),
                           try SignedAgentProfile.parse(response.content, target: target, revision: revision,
                               snapshot: true, controls: true).runtime?.workspaceAuthorization == event.id {
                            let workspace = destination.boundary.workspaceId
                            let npub = local.0.agentNpub
                            guard active(), destination.enabled, let runtime = destination.runtime else { throw IdentityError.locked }
                            if pending.value.name == "enrolWorkspace" {
                                let member = try await runtime.sync.addLocalAgentMember(connection, destination.workspace, agentNpub: npub)
                                guard active(), destination.enabled, destination.runtime === runtime,
                                      member.origin == target.origin, member.workspaceId == workspace, member.appNpub == target.app,
                                      member.ownerNpub == connection.signerNpub, member.humanNpub == connection.signerNpub
                                else { throw IdentityError.locked }
                                try await runtime.manager.confirmAgentGroups(connection, destination.workspace, npub: npub, encrypted: member.encrypted)
                                guard active(), destination.enabled, destination.runtime === runtime else { throw IdentityError.locked }
                                let binding = try await local.1.enroll(origin: target.origin, workspaceId: workspace,
                                    appNpub: target.app, trustedAuthors: [connection.signerNpub], encrypted: member.encrypted)
                                guard binding.enabled, binding.agentNpub == npub, binding.workspaceId == workspace,
                                      binding.origin == target.origin, binding.appNpub == target.app,
                                      binding.subscriptionId != nil, binding.cursor != nil else { throw IdentityError.locked }
                            } else {
                                guard let binding = state.bindings.first(where: {
                                    $0.enabled && $0.workspaceId == workspace && $0.appNpub == target.app &&
                                    $0.origin == target.origin && $0.agentNpub == npub && $0.trustedAuthors.first == connection.signerNpub
                                }) else { throw IdentityError.locked }
                                try await local.1.revokeEnrollment(bindingId: binding.id)
                            }
                            var completion = command
                            completion.completedWorkspaceEvent = event.id
                            proof = try await local.1.management(completion)
                        } else { proof = response }
                    }
                    catch {
                        // A crash after commit but before PUT leaves the signed request on the server.
                        // Read the durable receipt without reapplying the command.
                        guard active(), pending != nil else { throw error }
                        proof = try await local.1.management(.init(workspace: target.workspace, app: target.app,
                            snapshotRevision: revision, editRevision: 0, event: nil, controls: controls))
                    }
                    guard active() else { return }
                    let reply = try JSONDecoder().decode(AmbulandoCore.NostrEvent.self, from: JSONEncoder().encode(proof))
                    try await box.publishManagement(reply, revision: revision, target: target, controls: controls)
                    // Only accelerate readback on a matching result. A helper rejecting an
                    // invalid command must not start an unbounded GET/PUT loop.
                    let published = try SignedAgentProfile.parse(reply.content, target: target, revision: revision,
                                                                 snapshot: true, controls: controls)
                    if active(), pending?.value.request == published.request ||
                        (localChanges.contains(key) && signedProfiles[key]?.base == published.base) {
                        requestRefresh()
                    }
                } catch {
                    guard active() else { return }
                    failed = true
                }
            }
            guard active() else { return }
        }
        if failed { throw SignedAgentProfile.Failure.invalid }
    }

    func discardBlocked(_ key: String) async {
        guard let draft = blocked[key], let currentBox else { return }
        do {
            try await currentBox.discardManagement(draft)
            guard blocked[key] == draft else { return }
            blocked[key] = nil
            waiting.remove(key)
            requestRefresh()
        } catch { managementError = true }
    }

    func isHome(_ target: SignedAgentProfile.Target) -> Bool {
        localHosts[target.agent] == target.host && homeClients[target.agent] != nil
    }

    private func homeSnapshot(_ client: LocalAgentHostClient, target: SignedAgentProfile.Target,
                              controls: Bool, revision: UInt64, edit: SignedAgentProfile? = nil) async throws -> SignedAgentProfile {
        var event: AmbulandoLocalAgent.NostrEvent?
        if let edit {
            guard let currentBox, let model = spendingModel, let account, model.agentAccount == account,
                  let enabled = model.enabledWorkspaceEntries.first(where: {
                      $0.boundary.origin == target.origin && $0.boundary.appNpub == target.app &&
                      $0.boundary.workspaceId == target.workspace && $0.workspace.ownerNpub == model.connection?.signerNpub
                  }), let runtime = enabled.runtime else { throw IdentityError.locked }
            guard enabled.boundary.signerNpub == model.connection?.signerNpub,
                  enabled.connection.id == model.connection?.id else { throw IdentityError.locked }
            let members = try await runtime.store.reader.members(workspaceId: target.workspace)
            guard members.contains(where: { $0.npub == enabled.workspace.ownerNpub }),
                  members.contains(where: { $0.npub == AmbulandoCore.NostrKeys.npub(publicKeyHex: target.agent) })
            else { throw IdentityError.locked }
            let proof = try await currentBox.signHomeEdit(edit)
            guard model.agentAccount == account, enabled.enabled, enabled.runtime === runtime,
                  isHome(target), self.currentBox === currentBox else { throw IdentityError.locked }
            event = try JSONDecoder().decode(AmbulandoLocalAgent.NostrEvent.self, from: JSONEncoder().encode(proof))
        }
        let reply = try await client.management(.init(workspace: target.workspace, app: target.app,
            snapshotRevision: revision, editRevision: edit?.revision ?? 0, event: event, controls: controls))
        guard reply.pubkey == target.agent, reply.kind == SignedAgentProfile.kind, reply.tags == SignedAgentProfile.tags,
              AmbulandoLocalAgent.NostrSerialization.verify(reply) else { throw SignedAgentProfile.Failure.invalid }
        return try SignedAgentProfile.parse(reply.content, target: target, revision: revision, snapshot: true, controls: controls)
    }

    func signProfile(_ draft: SignedAgentProfile, scope: String?) async throws {
        let key = draft.controls ? "runtime-" + draft.target.agent : draft.target.agent
        guard let account, scope == account, let currentBox, let model = spendingModel, model.agentAccount == account,
              signedProfiles[key]?.target == draft.target, signedProfiles[key]?.base == draft.base,
              model.enabledWorkspaceEntries.contains(where: { $0.boundary.workspaceId == draft.target.workspace &&
                  $0.boundary.appNpub == draft.target.app && $0.boundary.origin == draft.target.origin }),
              entries.contains(where: { $0.agent == draft.target.agent && $0.hosts.count == 1 && $0.snapshot.host == draft.target.host }),
              (desiredProfiles[key]?.revision ?? 0) < UInt64.max else { throw SignedAgentProfile.Failure.invalid }
        var edit = SignedAgentProfile(target: draft.target, revision: (desiredProfiles[key]?.revision ?? 0) + 1,
            base: draft.base, request: UUID().uuidString.lowercased(), status: "pending", name: draft.name,
            displayName: draft.displayName, about: draft.about, instructions: draft.instructions, picture: draft.picture)
        edit.controls = draft.controls
        edit.durable = edit.supportsDurability
        if edit.homeEditable, isHome(edit.target), let client = homeClients[edit.target.agent], let previous = signedProfiles[key] {
            defer { requestRefresh() }
            let result = try await homeSnapshot(client, target: edit.target, controls: edit.controls,
                                                revision: previous.revision, edit: edit)
            guard self.currentBox === currentBox, model.agentAccount == account else { return }
            signedProfiles[key] = result
            localChanges.insert(key)
            return
        }
        guard blocked[key] == nil, !waiting.contains(key),
              desiredProfiles[key] == nil || desiredProfiles[key]?.request == signedProfiles[key]?.request || expired.contains(key)
        else { throw SignedAgentProfile.Failure.invalid }
        try await currentBox.enqueueManagement(edit)
        guard self.account == account else { return }
        waiting.insert(key)
        desiredProfiles[key] = edit
        requestRefresh()
    }

    func requestRefresh() { refreshRequested = true }

    func run(_ model: AppModel) async {
        router.reset()
        numes.reset()
        spendingCache = nil
        spendingModel = model
        let token = UUID()
        generation = token
        account = model.agentAccount
        legacy = .init()
        current = .init()
        currentKnown = false
        homeClients = [:]
        localHosts = [:]
        localChanges = []
        signedProfiles = [:]
        desiredProfiles = [:]
        blocked = [:]
        expired = []
        waiting = []
        managementError = false
        entries = []
        linked = [:]
        unbound = [:]
        legacyBox = nil
        currentBox = nil
        unavailable = false
        verification = .checking
        guard let account else { return }
        guard let connection = model.connection,
              let origin = try? TowerOrigin(connection.origin),
              let owner = AmbulandoCore.NostrKeys.publicKeyHex(npub: connection.signerNpub) else {
            verification = .failed
            return
        }
        func active() -> Bool { !Task.isCancelled && generation == token && model.agentAccount == account }
        while model.sync == nil && active() { try? await Task.sleep(for: .seconds(1)) }
        guard active(), let sync = model.sync else { return }
        numes.record = OpenRouterRecord(origin: origin, owner: owner, identity: sync.identity, transport: sync.transport, numes: true)
        router.record = OpenRouterRecord(origin: origin, owner: owner, identity: sync.identity, transport: sync.transport)
        let boxes = Boxes(
            legacy: AgentMailbox(origin: origin, owner: owner, identity: sync.identity, transport: sync.transport, namespace: .v1),
            current: AgentMailbox(origin: origin, owner: owner, identity: sync.identity, transport: sync.transport, namespace: .v2))
        legacyBox = boxes.legacy
        currentBox = boxes.current
        // Local-first: render the cached roster before any network work.
        let cachedLegacy = try? await boxes.legacy.cached()
        let cachedCurrent = try? await boxes.current.cached()
        let known = await boxes.current.hasCache()
        if active() { apply(legacy: cachedLegacy ?? .init(), current: cachedCurrent ?? .init(), known: known && cachedCurrent != nil) }
        if active() {
            try? await refreshManagement(boxes.current, connection: connection, owner: owner, locals: [],
                                         heartbeat: false, cachedOnly: true, active: active)
        }
        var nextBeat = Date.distantPast
        while active() {
            refreshRequested = false
            do {
                let heartbeat = Date() >= nextBeat
                let descriptor = model.fixture == nil ? MacLocalAgentBridge.loadDescriptor() : nil
                try await poll(boxes, identity: sync.identity, owner: owner, connection: connection,
                               descriptor: descriptor, heartbeat: heartbeat, active: active)
                if heartbeat { nextBeat = Date().addingTimeInterval(60) }
            } catch {
                guard active() else { return }
                unavailable = true
            }
            for _ in 0..<15 where active() && !refreshRequested { try? await Task.sleep(for: .seconds(1)) }
        }
    }

    private static func same(_ a: AgentMailbox.State, _ b: AgentMailbox.State) -> Bool {
        // Account records are immutable at a given service revision. Local drafts can share a
        // revision, so compare request identifiers as well.
        a.records.mapValues(\.revision) == b.records.mapValues(\.revision) &&
            a.queued.mapValues(\.request) == b.queued.mapValues(\.request) &&
            a.seen == b.seen && a.deliveryFailed == b.deliveryFailed
    }

    private func apply(legacy: AgentMailbox.State, current: AgentMailbox.State, known: Bool) {
        if !Self.same(self.legacy, legacy) { self.legacy = legacy }
        if !Self.same(self.current, current) { self.current = current }
        if currentKnown != known { currentKnown = known }
        publish()
    }

    private func publish() {
        let next = OwnedAgentRoster.entries(legacy: legacy, current: current, currentKnown: currentKnown)
        if next != entries { entries = next }
    }

    private func poll(_ boxes: Boxes, identity: IdentityService, owner: String, connection: ConnectionRecord,
                      descriptor: HostControlEndpointDescriptor?, heartbeat: Bool, active: () -> Bool,
                      readRows: ((LocalAgentHostClient) async throws -> [LocalAgentSummary])? = nil) async throws {
        do { try await identity.requireSigner(npub: connection.signerNpub) }
        catch {
            if active() {
                linked = [:]
                unbound = [:]
                verification = .failed
            }
            throw error
        }
        var result = Verification.unavailable
        var locals = [(LocalAgentSummary, LocalAgentHostClient, String, AgentSettings)]()
        var available = [String: String]()
        var deviceId: String?
        if let descriptor {
            let helper = LocalAgentHostClient(descriptor: descriptor)
            let rows: [LocalAgentSummary]
            do {
                if let readRows { rows = try await readRows(helper) }
                else { rows = try await helper.agents() }
                result = .verified
                deviceId = rows.first?.deviceId
                if deviceId == nil { deviceId = try? await helper.device().deviceId }
            }
            catch {
                guard active() else { return }
                rows = []
            }
            for row in rows {
                guard active() else { return }
                guard let key = AmbulandoCore.NostrKeys.publicKeyHex(npub: row.agentNpub) else {
                    result = .failed
                    continue
                }
                let client = helper.scoped(to: row.id)
                do {
                    if let settings = try await client.accountSettings(owner: owner, origin: connection.origin, agent: key) {
                        locals.append((row, client, key, settings))
                    } else { available[row.id] = row.agentNpub }
                } catch { result = .failed }
            }
        }
        guard active() else { return }
        if verification != result { verification = result }
        var verified = [String: String]()
        for (row, _, _, _) in locals { verified[row.id] = row.agentNpub }
        let previouslyLinked = linked
        let legacyLocals = locals.filter { $0.0.controlPlaneAgentId == nil }
        localHosts = Dictionary(legacyLocals.map { ($0.2, AmbulandoCore.SHA256Hex.of($0.0.deviceId)) }, uniquingKeysWith: { _, _ in "" })
        homeClients = Dictionary(legacyLocals.map { ($0.2, $0.1) }, uniquingKeysWith: { a, _ in a })
        // Read the helper before any network work. A restart reconstructs unsent state from its durable receipt.
        for (_, client, agent, _) in legacyLocals {
            guard let model = spendingModel, let entry = entries.first(where: { $0.agent == agent && $0.hosts.count == 1 }),
                  localHosts[agent] == entry.snapshot.host, let state = try? await client.state(), active() else { continue }
            for controls in [true, false] {
                let key = controls ? "runtime-" + agent : agent
                let old = signedProfiles[key]
                guard let binding = state.bindings.first(where: { binding in
                    binding.enabled && binding.origin == connection.origin && binding.trustedAuthors.first == connection.signerNpub &&
                    (old == nil || old?.target.workspace == binding.workspaceId) &&
                    model.enabledWorkspaceEntries.contains { $0.connection.id == connection.id &&
                        $0.boundary.workspaceId == binding.workspaceId && $0.boundary.appNpub == binding.appNpub }
                }) else { continue }
                let target = SignedAgentProfile.Target(origin: connection.origin, owner: owner, host: entry.snapshot.host,
                    agent: agent, workspace: binding.workspaceId, app: binding.appNpub)
                if let result = try? await homeSnapshot(client, target: target, controls: controls, revision: old?.revision ?? 1),
                   active(), signedProfiles[key] == old, old?.base != result.base {
                    signedProfiles[key] = result
                    localChanges.insert(key)
                }
            }
        }
        guard active() else { return }
        if linked != verified { linked = verified }
        if unbound != available { unbound = available }

        let destinations = locals.filter { $0.0.providerMode == .byoOpenRouter }.map {
            MacRouterAccount.Target(client: $0.1, owner: owner, origin: connection.origin, agent: $0.2)
        }
        await router.refresh(destinations, active: active)
        guard active() else { return }
        let numesTargets = locals.filter { $0.0.providerMode == .byoNumes }.map {
            MacRouterAccount.Target(client: $0.1, owner: owner, origin: connection.origin, agent: $0.2, numes: true)
        }
        await numes.refresh(numesTargets, active: active)
        guard active() else { return }

        // v2 first, so legacy drafts for agents whose host already moved stay local for review.
        var fresh = current
        var known = currentKnown
        var currentFailed = false
        do {
            fresh = try await boxes.current.refresh(deliver: { $0.spendingRequest != nil })
            known = true
        } catch {
            try Task.checkCancellation()
            currentFailed = true
        }
        guard active() else { return }
        let freshLegacy: AgentMailbox.State
        do { freshLegacy = try await boxes.legacy.refresh(deliver: { _ in false }) }
        catch {
            guard active() else { return }
            // Legacy roster failure must not starve signed v3 requests and receipts.
            do {
                try await refreshManagement(boxes.current, connection: connection, owner: owner, locals: locals,
                                            heartbeat: heartbeat, active: active)
                if active() { managementError = false }
            } catch { if active() { managementError = true } }
            throw error
        }
        guard active() else { return }
        apply(legacy: freshLegacy, current: fresh, known: known)
        let failed = freshLegacy.deliveryFailed || fresh.deliveryFailed || currentFailed
        if unavailable != failed { unavailable = failed }

        do {
            try await refreshManagement(boxes.current, connection: connection, owner: owner, locals: locals,
                                        heartbeat: heartbeat, active: active)
            if active() { managementError = false }
        } catch {
            if active() { managementError = true }
        }
        var served = Set<String>()
        for (row, client, key, initial) in legacyLocals {
            guard active() else { return }
            let host = AmbulandoCore.SHA256Hex.of(row.deviceId)
            served.insert(host + key)
            let newlyLinked = previouslyLinked[row.id] != row.agentNpub
            // A helper without a separate v2 revision counter would misread `p_` revisions.
            let v2Ready = initial.profileRevision != nil && !currentFailed
            try await hostLegacy(row, client: client, key: key, host: host, initial: initial, state: freshLegacy,
                                 box: boxes.legacy, owner: owner, identity: identity, connection: connection,
                                 heartbeat: heartbeat || newlyLinked, retiring: v2Ready, active: active)
            guard v2Ready else { continue }
            try await hostCurrent(row, client: client, key: key, host: host, state: fresh, box: boxes.current,
                                  owner: owner, identity: identity, connection: connection,
                                  heartbeat: heartbeat || newlyLinked, active: active)
        }
        // Withdraw this Mac's v2 snapshots for agents it no longer runs for this account
        // (removed or unlinked). Only after a complete, verified helper read.
        guard result == .verified, !currentFailed, let deviceId, active() else { return }
        let host = AmbulandoCore.SHA256Hex.of(deviceId)
        for snapshot in fresh.records.values where snapshot.key == snapshot.id && snapshot.host == host &&
            snapshot.status != "offline" && !served.contains(host + snapshot.agent) {
            var withdrawn = snapshot
            withdrawn.status = "offline"
            withdrawn.revision = try AccountAgent.next(snapshot.revision)
            try await publish(withdrawn, box: boxes.current, namespace: .v2, identity: identity,
                              connection: connection, active: active)
        }
    }

    private func hostLegacy(_ row: LocalAgentSummary, client: LocalAgentHostClient, key: String, host: String,
                            initial: AgentSettings, state: AgentMailbox.State, box: AgentMailbox, owner: String,
                            identity: IdentityService, connection: ConnectionRecord, heartbeat: Bool,
                            retiring: Bool, active: () -> Bool) async throws {
        let suffix = String(AmbulandoCore.SHA256Hex.of(host + key).prefix(60))
        let previous = state.records["s_" + suffix]
        // Once this host serves v2, v1 is kept only as a receipt channel for old clients.
        let migrated = initial.migrated == true || retiring
        let settings = initial
        var snapshot = AccountAgent(owner: owner, host: host, agent: key, machine: row.deviceName,
                                    name: settings.name.isEmpty ? row.name : settings.name,
                                    displayName: settings.displayName, about: settings.about,
                                    instructions: settings.instructions, base: settings.base,
                                    status: settings.status, request: settings.request)
        if migrated {
            // Old clients only: never start a v1 record, receipt their edits, then mark it retired once.
            guard let previous else { return }
            if previous.request != settings.request {
                snapshot.status = settings.status
            } else if !["offline", "rejected"].contains(previous.status) {
                snapshot.status = "offline"
            } else { return }
        } else {
            guard heartbeat || previous?.base != settings.base || previous?.request != settings.request else { return }
        }
        snapshot.revision = try AccountAgent.next(previous?.revision ?? "0")
        try await publish(snapshot, box: box, namespace: .v1, identity: identity, connection: connection, active: active)
    }

    private func hostCurrent(_ row: LocalAgentSummary, client: LocalAgentHostClient, key: String, host: String,
                             state: AgentMailbox.State, box: AgentMailbox, owner: String, identity: IdentityService,
                             connection: ConnectionRecord, heartbeat: Bool, active: () -> Bool) async throws {
        let id = "s_" + String(AmbulandoCore.SHA256Hex.of(host + key).prefix(60))
        guard let settings = try await client.accountSettings(owner: owner, origin: connection.origin, agent: key,
                                                              namespace: "v2"), active() else { return }
        let previous = state.records[id]
        let spending = try? await spendingSnapshot(client, state: state, previous: previous, owner: owner,
                                                   key: key, host: host, base: settings.base, active: active)
        let usesRouter = row.providerMode == .byoOpenRouter
        guard heartbeat || previous?.usesOpenRouter != usesRouter || previous?.spending != spending || previous == nil || previous?.base != settings.base || previous?.request != settings.request ||
              previous?.status != settings.status else { return }
        var snapshot = AccountAgent(owner: owner, host: host, agent: key, machine: row.deviceName,
                                    name: settings.name.isEmpty ? row.name : settings.name,
                                    displayName: settings.displayName, about: settings.about,
                                    instructions: settings.instructions, base: settings.base,
                                    status: settings.status, request: settings.request)
        snapshot.usesOpenRouter = usesRouter
        snapshot.spending = spending
        snapshot.revision = try AccountAgent.next(previous?.revision ?? "0")
        try await publish(snapshot, box: box, namespace: .v2, identity: identity, connection: connection, active: active)
    }

    // Share one signed read per account across all agents in a heartbeat. Never used for execution.
    private func spendingState(_ model: AppModel, scope: WorkspaceBoundary, live: LocalAgentStateSnapshot,
                               fresh: Bool) async -> (String, Date?) {
        let config = live.provider
        if config.spendingRevoked == true { return ("revoked", nil) }
        if config.tinfoilGrantId == nil { return ("off", nil) }
        do {
            if fresh || spendingCache?.scope != scope.id || (spendingCache?.date.timeIntervalSinceNow ?? -60) <= -60 {
                let payer = try await model.relayClient()
                let origin = ManagedRelayPayerClient.origin
                let account = try ManagedRelayAccount.parse(try await payer.account(origin: origin), payer: scope.signerNpub)
                let history = try await payer.grants(origin: origin)
                guard model.selectedWorkspaceBoundary == scope, !Task.isCancelled else { return ("unknown", nil) }
                spendingCache = (scope.id, Date(), account, history)
            }
            guard let cache = spendingCache, cache.scope == scope.id else { return ("unknown", nil) }
            let row = try RelayGrantRecord.resolve(cache.history, account: cache.account, payer: scope.signerNpub,
                agent: live.health.agentNpub, workspace: scope.workspaceId, config: config)
            return ("active", config.spendingTerm == nil ? row?.expiry : config.spendingUntil)
        } catch let failure as SpendingFailure { return (failure.rawValue, config.spendingUntil) }
        catch { return ("unknown", nil) }
    }

    private func spendingSnapshot(_ client: LocalAgentHostClient, state: AgentMailbox.State, previous: AccountAgent?,
                                  owner: String, key: String, host: String, base: String,
                                  active: () -> Bool) async throws -> AccountAgent.Spending? {
        guard let model = spendingModel, let scope = model.selectedWorkspaceBoundary,
              AmbulandoCore.NostrKeys.publicKeyHex(npub: scope.signerNpub) == owner, active() else { return nil }
        var live = try await client.state()
        guard live.provider.mode == .managedTinfoil, live.provider.managedBoundary == scope.id,
              AmbulandoCore.NostrKeys.publicKeyHex(npub: live.health.agentNpub) == key else { return nil }

        func authority(_ snapshot: LocalAgentStateSnapshot) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let bindings = snapshot.bindings.sorted { $0.id < $1.id }.map { binding in
                var copy = binding
                copy.cursor = nil
                return copy
            }
            let config = snapshot.provider
            return WorkspaceBoundary.digest([scope.id, owner, host, key, config.spendingGeneration?.uuidString ?? "",
                config.tinfoilGrantId ?? "", config.tinfoilPayerAccountId ?? "", try encoder.encode(bindings).base64EncodedString()])
        }
        let durations: [Int: SpendingTerm] = [86400: .day, 604800: .week, 1814400: .threeWeeks, 0: .forever]
        let now = Int(Date().timeIntervalSince1970)
        if let previous, previous.base == base,
           let edit = state.records[AccountAgent.profileKey(agent: key)], let request = edit.spendingRequest,
           state.records.values.filter({ $0.agent == key && $0.key == $0.id }).count == 1,
           edit.acceptsSpending(snapshot: previous, authority: try authority(live),
                                after: live.provider.spendingRevision ?? 0, now: now),
           request.action != "renew" || (live.provider.spendingTerm == durations[request.duration] &&
               live.provider.spendingRevoked != true),
           request.action != "revoke" || request.duration == 0, active() {
            if request.action == "renew" {
                let (status, _) = await spendingState(model, scope: scope, live: live, fresh: true)
                guard ["active", "expired"].contains(status), active() else { return nil }
            }
            try await model.updateSpending(client, state: live, scope: scope,
                term: request.action == "revoke" ? nil : durations[request.duration], remote: request)
            spendingCache = nil
            live = try await client.state()
        }
        guard active(), model.selectedWorkspaceBoundary == scope else { return nil }
        let config = live.provider
        let generation = try authority(live)
        let (status, until) = await spendingState(model, scope: scope, live: live,
                                                 fresh: previous?.spending?.authority != generation)
        guard active(), model.selectedWorkspaceBoundary == scope else { return nil }
        return .init(payer: owner, state: status, authority: generation,
                     duration: durations.first { $0.value == config.spendingTerm }?.key,
                     expiresAt: until.map { Int($0.timeIntervalSince1970) },
                     request: config.spendingReceipt)
    }

    private func publish(_ snapshot: AccountAgent, box: AgentMailbox, namespace: AgentMailbox.Namespace,
                         identity: IdentityService, connection: ConnectionRecord, active: () -> Bool) async throws {
        try await identity.requireSigner(npub: connection.signerNpub)
        guard active() else { return }
        do { try await box.put(snapshot) }
        catch {
            guard active() else { return }
            unavailable = true
            return
        }
        guard active() else { return }
        if namespace == .v2 {
            current.records[snapshot.id] = snapshot
            current.seen[snapshot.id] = Date()
        } else {
            legacy.records[snapshot.id] = snapshot
            legacy.seen[snapshot.id] = Date()
        }
        publish()
    }

    func link(_ row: LocalAgentSummary, model: AppModel) async {
        guard let account, model.agentAccount == account, unbound[row.id] == row.agentNpub,
              let connection = model.connection, let sync = model.sync,
              let owner = AmbulandoCore.NostrKeys.publicKeyHex(npub: connection.signerNpub),
              let key = AmbulandoCore.NostrKeys.publicKeyHex(npub: row.agentNpub),
              let descriptor = MacLocalAgentBridge.loadDescriptor() else { return }
        do {
            try await sync.identity.requireSigner(npub: connection.signerNpub)
            guard model.agentAccount == account else { return }
            _ = try await LocalAgentHostClient(descriptor: descriptor).scoped(to: row.id)
                .accountSettings(owner: owner, origin: connection.origin, agent: key, link: true)
            refreshRequested = true
        } catch { unavailable = true }
    }

    func discard(_ draft: AccountAgent) async throws {
        let v2 = draft.key == draft.profileKey
        guard let box = v2 ? currentBox : legacyBox else { throw IdentityError.locked }
        try await box.discard(draft)
        guard box === (v2 ? currentBox : legacyBox) else { return }
        if v2 { current.queued[draft.key] = nil } else { legacy.queued[draft.key] = nil }
        publish()
        refreshRequested = true
    }
}

extension MacAccountAgents {
    func presence(_ entry: OwnedAgentEntry, now: Date) -> String {
        OwnedAgentRoster.online(entry, now: now) ? "Online" : "Offline"
    }
}

struct MacAccountAgentDetail: View {
    @Environment(MacUI.self) private var ui
    @Environment(AppModel.self) private var model
    let entry: OwnedAgentEntry
    var now = Date()
    private var roster: MacAccountAgents { ui.accountAgents }
    @State private var failed = false

    var body: some View {
        if let profile = roster.signedProfiles[entry.agent], profile.target.host == entry.snapshot.host {
            SignedProfileForm(snapshot: profile, entry: entry, roster: roster, scope: model.agentAccount)
                .id(entry.snapshot.id)
        } else {
            Section("Account profile") {
                Text(entry.title).font(.headline)
                Text(entry.snapshot.machine)
                if let block = entry.block { Text(block.rawValue) }
                Text(roster.managementError ? "Signed settings unavailable. Retry when connected." :
                    "Waiting for a signed profile from the home Mac. Check that its helper is up to date and enrolled.")
                Button("Retry") { roster.requestRefresh() }
            }
        }
        let earlier = entry.legacyQueued + [entry.queued].compactMap { $0 }.filter { $0.spendingRequest == nil }
        ForEach(earlier, id: \.request) { draft in
            Section("Earlier unsigned draft") {
                Text("This draft cannot be delivered automatically. Review and copy any changes into a new signed edit.")
                Text([draft.name, draft.displayName, draft.about, draft.instructions].joined(separator: "\n")).textSelection(.enabled)
                Button("Discard draft", role: .destructive) {
                    Task { do { try await roster.discard(draft) } catch { failed = true } }
                }
                if failed { Text("Could not discard this draft.") }
            }
        }
    }
}

#if DEBUG
/// Offline fixture for the account editor regression. Only accepts the disposable test origin.
/// Keeps v1 and v2 namespaces separate, as the private-records service does.
private actor AgentMailboxFixture: HTTPTransport {
    private var records = [String: [String: [String: String]]]()

    func keys(_ namespace: AgentMailbox.Namespace) -> [String] { Array(records[namespace.rawValue, default: [:]].keys) }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, url.host == "agents.invalid",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else { throw URLError(.badURL) }
        let parts = url.pathComponents
        guard let index = parts.firstIndex(of: "private"), parts.count > index + 1 else { throw URLError(.badURL) }
        let namespace = parts[index + 1]
        guard let body = request.httpBody else {
            return (try JSONEncoder().encode(["items": Array(records[namespace, default: [:]].values)]), response)
        }
        let input = try JSONDecoder().decode([String: String].self, from: body)
        let key = url.lastPathComponent
        let revision = records[namespace]?[key]?["revision"] ?? "0"
        guard input["expected_revision"] == revision, let ciphertext = input["ciphertext"] else {
            throw URLError(.badServerResponse)
        }
        let record = ["key": key, "revision": try AccountAgent.next(revision),
                      "ciphertext": ciphertext, "updated_at": Date().ISO8601Format()]
        records[namespace, default: [:]][key] = record
        return (try JSONEncoder().encode(record), response)
    }
}

extension MacAccountAgents {
    /// Runs before normal app startup. Only synthetic identities and temporary helper state.
    static func integrationCheck(model: AppModel, ui: MacUI) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = try LocalAgentRegistry(hostRoot: root.appendingPathComponent("host"), baseParent: root.appendingPathComponent("homes"), secretStore: InMemorySecretStore(), deviceName: "Fixture")
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let server = try HostControlServer(registry: registry, descriptorURL: root.appendingPathComponent("control.json"))
        let descriptor = try await server.start()
        defer { server.stop() }
        let identity = IdentityService(vaultURL: root.appendingPathComponent("vault"), secrets: MacRegressionVaultStore())
        let bytes = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        try await identity.importIdentity(nsec: Bech32.encode(hrp: "nsec", data: bytes), pin: "135790")
        let owner = try await identity.publicKeyHex()
        let offline = ProcessInfo.processInfo.arguments.contains("-AmbulandoMailboxFixture")
        let endpoint = offline ? "https://agents.invalid" : ProcessInfo.processInfo.environment["AMBULANDO_TEST_PRIVATE_ORIGIN"]
        let fixture = AgentMailboxFixture()
        let transport: any HTTPTransport = offline ? fixture : URLSessionTransport()
        guard let address = endpoint,
              let npub = AmbulandoCore.NostrKeys.npub(publicKeyHex: owner),
              let agent = AmbulandoCore.NostrKeys.publicKeyHex(npub: descriptor.agentNpub) else { throw IdentityError.locked }
        let origin = try TowerOrigin(address)
        let connection = ConnectionRecord(origin: origin, signerNpub: npub, towerNpub: nil)
        let client = LocalAgentHostClient(descriptor: descriptor).scoped(to: "primary")
        let linkedSettings = try await client.accountSettings(owner: owner, origin: address, agent: agent, link: true)
        func boxes(_ folder: String) -> Boxes {
            Boxes(legacy: AgentMailbox(origin: origin, owner: owner, identity: identity, transport: transport,
                                       root: root.appendingPathComponent(folder), namespace: .v1),
                  current: AgentMailbox(origin: origin, owner: owner, identity: identity, transport: transport,
                                        root: root.appendingPathComponent(folder), namespace: .v2))
        }
        let host = MacAccountAgents()
        let remote = ui.accountAgents
        let hostBoxes = boxes("host-mailbox"), remoteBoxes = boxes("remote")
        remote.account = address
        remote.legacyBox = remoteBoxes.legacy
        remote.currentBox = remoteBoxes.current
        host.account = address
        host.legacyBox = hostBoxes.legacy
        host.currentBox = hostBoxes.current
        func tick(_ local: Bool) async throws {
            try await (local ? host : remote).poll(local ? hostBoxes : remoteBoxes, identity: identity, owner: owner,
                connection: connection, descriptor: local ? descriptor : nil, heartbeat: true, active: { true })
        }
        // Before upgrade an old host published a v1 snapshot that an old Mac client still reads.
        let rows = try await LocalAgentHostClient(descriptor: descriptor).agents()
        guard let settings = linkedSettings, let row = rows.first(where: { $0.id == "primary" }) else { throw IdentityError.locked }
        let hostId = AmbulandoCore.SHA256Hex.of(row.deviceId)
        var legacySnapshot = AccountAgent(owner: owner, host: hostId, agent: agent, machine: row.deviceName, name: row.name,
                                          displayName: settings.displayName, about: settings.about,
                                          instructions: settings.instructions, base: settings.base,
                                          status: settings.status, request: settings.request)
        try await hostBoxes.legacy.put(legacySnapshot)
        try await tick(true)
        try await tick(false)
        guard let entry = remote.entries.first else { throw IdentityError.locked }
        try MacThreadRegression.require(entry.namespace == .v2 && entry.hosts.count == 1 && entry.canEdit,
                                        "Host created the v2 snapshot; one verified host allows editing")
        try MacThreadRegression.require(remote.current.records[entry.snapshot.profileKey] == nil, "No p_ before the first edit")
        if offline {
            let engine = try await registry.engine(id: "primary")
            let workspace = "11111111-1111-4111-8111-111111111111"
            let app = "npub1fixture"
            try engine.db.saveBinding(.init(origin: address, workspaceId: workspace, appNpub: app,
                                            agentNpub: descriptor.agentNpub, trustedAuthors: [npub]))
            let target = SignedAgentProfile.Target(origin: address, owner: owner, host: hostId, agent: agent,
                                                    workspace: workspace, app: app)
            for controls in [false, true] {
                let snapshotKey = (controls ? "r_" : "s_") + String(entry.snapshot.id.dropFirst(2))
                let editKey = (controls ? "c_" : "p_") + String(entry.snapshot.profileKey.dropFirst(2))
                func publish(_ revision: UInt64, edit: AgentMailbox.ManagementRecord?) async throws {
                    let proof = try edit.map { try JSONDecoder().decode(AmbulandoLocalAgent.NostrEvent.self, from: JSONEncoder().encode($0.event)) }
                    let result = try await client.management(.init(workspace: workspace, app: app, snapshotRevision: revision,
                        editRevision: edit?.value.revision ?? 0, event: proof, controls: controls))
                    let event = try JSONDecoder().decode(AmbulandoCore.NostrEvent.self, from: JSONEncoder().encode(result))
                    try await hostBoxes.current.publishManagement(event, revision: revision, target: target, controls: controls)
                }
                try await publish(1, edit: nil)
                let first = try await remoteBoxes.current.managementRecords(targets: [target])
                guard let snapshot = first[snapshotKey]?.value else { throw IdentityError.locked }
                let pending = controls ? snapshot.command(.stop, argument: "", subject: "", sequence: 1) :
                    SignedAgentProfile(target: target, revision: 1, base: snapshot.base, request: UUID().uuidString.lowercased(),
                        status: "pending", name: "Fixture", displayName: "Test", about: "Synthetic", instructions: "Test only", picture: "")
                if !controls {
                    var active: ProfileEditSession? = ProfileEditSession(snapshot)
                    guard let editor = active else { throw IdentityError.locked }
                    let field = Bindable(wrappedValue: editor).projectedValue.value.name
                    field.wrappedValue = pending.name
                    let submitted = editor.value
                    active = nil
                    active = ProfileEditSession(snapshot)
                    field.wrappedValue = "Delayed field update"
                    try MacThreadRegression.require(submitted.name == pending.name && active?.value == snapshot,
                                                    "Old text bindings cannot alter submitted or reopened edits")
                }
                try await remoteBoxes.current.enqueueManagement(pending)
                _ = try await remoteBoxes.current.managementRecords(targets: [target])
                let received = try await hostBoxes.current.managementRecords(targets: [target])
                guard let edit = received[editKey] else { throw IdentityError.locked }
                try await publish(2, edit: edit)
                let final = try await remoteBoxes.current.managementRecords(targets: [target])
                guard let receipt = final[snapshotKey]?.value, receipt.status == "applied",
                      receipt.request == pending.request, controls ? receipt.runtime?.desired == "stopped" : receipt.name == "Fixture"
                else { throw IdentityError.locked }
                remote.signedProfiles[controls ? "runtime-" + agent : agent] = receipt
            }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 920),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            for tab in MacAgentTab.allCases {
                let view = NSHostingView(rootView: Form {
                    if tab == .overview { MacAccountAgentDetail(entry: entry) }
                    MacAccountControls(entry: entry, tab: tab, roster: remote, scope: address)
                }.formStyle(.grouped).environment(model).environment(ui).frame(width: 760, height: 920))
                window.contentView = view
                window.orderFront(nil)
                try await Task.sleep(for: .milliseconds(250))
                view.layoutSubtreeIfNeeded()
                guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw IdentityError.locked }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                if let directory = ProcessInfo.processInfo.environment["AMBULANDO_FIXTURE_OUTPUT"] {
                    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent(tab.rawValue + ".png"))
                }
            }
            print("PASS signed owner profile and runtime, encrypted CAS roundtrip, four rendered tabs")
        }
        if offline {
            let v1Keys = await fixture.keys(.v1)
            try MacThreadRegression.require(v1Keys == [legacySnapshot.id], "No new v1 slots once v2 is served")
            // Old clients cannot authorize edits after migration.
            let old = AgentMailbox(origin: origin, owner: owner, identity: identity, transport: transport,
                                   root: root.appendingPathComponent("old-client"), namespace: .v1)
            let oldView = try await old.refresh()
            legacySnapshot = try oldView.records[legacySnapshot.id].unwrap()
            try MacThreadRegression.require(legacySnapshot.status == "offline", "Old clients see the retired host as offline")
            var oldEdit = try legacySnapshot.pending(after: "0")
            oldEdit.name = "Old app"
            try await old.enqueue(oldEdit)
            _ = try await old.refresh()
            try await tick(true)
            let oldReceipt = try await old.refresh()
            try MacThreadRegression.require(oldReceipt.records[legacySnapshot.id]?.request != oldEdit.request,
                                            "Legacy edit cannot receive an applied acknowledgement")
            let unchanged = try await client.profile()
            try MacThreadRegression.require(unchanged?.name != oldEdit.name, "Legacy edit after migration not applied")
            try await tick(false)
            try MacThreadRegression.require(remote.entries.first?.namespace == .v2 && remote.entries.first?.status == .upToDate,
                                            "Legacy receipt does not disturb the v2 profile")

            // A stale descriptor must not authorize an empty account or suppress remote records.
            let stale = HostControlEndpointDescriptor(version: descriptor.version, port: descriptor.port,
                token: UUID().uuidString, pid: descriptor.pid, agentNpub: descriptor.agentNpub)
            try await host.poll(hostBoxes, identity: identity, owner: owner, connection: connection,
                                descriptor: stale, heartbeat: false, active: { true })
            try MacThreadRegression.require(host.verification == .unavailable && host.linked.isEmpty && !host.entries.isEmpty,
                                            "Distinguish failed verification from an empty helper")
            try await host.poll(hostBoxes, identity: identity, owner: owner, connection: connection,
                                descriptor: nil, heartbeat: false, active: { true })
            try MacThreadRegression.require(host.verification == .unavailable, "Missing descriptor is not an empty roster")
            try await host.poll(hostBoxes, identity: identity, owner: owner, connection: connection,
                                descriptor: descriptor, heartbeat: false, active: { true }, readRows: { helper in
                var rows = try await helper.agents()
                rows[0].agentNpub = "invalid"
                return rows
            })
            try MacThreadRegression.require(host.verification == .failed && host.linked.isEmpty && host.unbound.isEmpty,
                                            "Invalid identity must not become linkable")
            try MacThreadRegression.require(host.current.records[entry.snapshot.id]?.status != "offline",
                                            "Failed verification never withdraws a host")
            try await tick(true)
            try MacThreadRegression.require(host.verification == .verified && host.linked["primary"] == descriptor.agentNpub,
                                            "Reconnect the verified local identity")
            try await tick(false)
            let bridge = ui.localAgent
            await bridge.readEndpoint(descriptor)
            try MacThreadRegression.require(bridge.reachability == .connected && bridge.agents.count == 1,
                                            "Read isolated helper")
            let columns = MacAgentsColumns {
                ScrollView { MacUnifiedAgentList(rows: UnifiedAgent.merge(local: [], owned: remote.entries, workspace: []),
                                                 filter: .all, query: "", now: Date(), selected: nil) { _ in } }
            } detail: {
                ScrollView { Form { MacAccountAgentDetail(entry: entry) } }
            }.environment(ui).environment(model)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let hosting = NSHostingView(rootView: columns)
            window.contentView = hosting
            let invalidated = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking {
                _ = bridge.agents
                _ = bridge.state
                _ = remote.entries
                _ = remote.current
                _ = remote.legacy
            } onChange: { invalidated.withLock { $0 = true } }
            for index in 0..<20 {
                window.setContentSize(NSSize(width: index.isMultiple(of: 2) ? 580 : 1010, height: 500))
                window.layoutIfNeeded()
                await bridge.readEndpoint(descriptor)
                try await tick(false)
                window.layoutIfNeeded()
                try MacThreadRegression.require(hosting.bounds.width >= 580, "Roster fits resized hosting view")
            }
            try MacThreadRegression.require(!invalidated.withLock { $0 },
                                            "Unchanged polls must not invalidate the hosting graph")
        }
        let rowsView = UnifiedAgent.merge(local: [], owned: remote.entries, workspace: [])
        let view = NSHostingView(rootView: MacUnifiedAgentList(rows: rowsView, filter: .mine, query: "", now: Date(), selected: nil) { _ in }
            .environment(ui).environment(model).frame(width: 640))
        try MacThreadRegression.require(view.fittingSize.height > 40, "Agent roster rendered")
        let detail = NSHostingView(rootView: Form { MacAccountAgentDetail(entry: entry) }.environment(ui).environment(model).frame(width: 390))
        try MacThreadRegression.require(detail.fittingSize.height > 40, "Inline account detail rendered")

        // Retired profile slots cannot bypass owner approval.
        var unsigned = try entry.draft()
        unsigned.name = "Unsigned change"
        try await remoteBoxes.current.put(unsigned)
        try await tick(true)
        let profile = try await client.profile()
        try MacThreadRegression.require(profile?.name != unsigned.name, "Unsigned edit was not applied")
        // Removing the agent from this Mac withdraws its v2 host snapshot; edits are then blocked.
        if offline {
            try await host.poll(hostBoxes, identity: identity, owner: owner, connection: connection,
                                descriptor: descriptor, heartbeat: true, active: { true }, readRows: { _ in [] })
            try await tick(false)
            try MacThreadRegression.require(remote.entries.first?.block == .hostWithdrawn, "Withdrawn host blocks edits")
        }
        await registry.shutdownAll()
        await remote.run(model)
        try MacThreadRegression.require(remote.entries.isEmpty && remote.current.records.isEmpty, "Sign out clears records")
    }
}

private extension Optional {
    func unwrap() throws -> Wrapped {
        guard let value = self else { throw IdentityError.locked }
        return value
    }
}
#endif

// AppKit can still access a text binding while its field is being removed.
// Give every editing session independent storage that survives those callbacks.
@MainActor @Observable
private final class ProfileEditSession {
    var value: SignedAgentProfile
    init(_ snapshot: SignedAgentProfile) { value = snapshot }

    func matches(_ snapshot: SignedAgentProfile) -> Bool {
        value.target == snapshot.target && value.base == snapshot.base
    }
}

private struct SignedProfileForm: View {
    let snapshot: SignedAgentProfile
    let entry: OwnedAgentEntry
    let roster: MacAccountAgents
    let scope: String?
    @State private var draft: ProfileEditSession?
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        let desired = roster.desiredProfiles[entry.agent]
        let pending = roster.waiting.contains(entry.agent) || (!roster.expired.contains(entry.agent) && desired != nil && desired?.request != snapshot.request)
        Section("Account profile") {
            LabeledContent("Runs on", value: entry.snapshot.machine)
            LabeledContent("Host", value: roster.presence(entry, now: Date()))
            LabeledContent("Workspace", value: snapshot.target.workspace)
            ManagementDelivery(key: entry.agent, roster: roster)
            LabeledContent("Remote receipt", value: pending ? "Pending" : snapshot.status.capitalized)
            if roster.managementError { Text("Sync failed. Showing the last verified settings.").foregroundStyle(.orange) }
            if pending, let desired, desired.target == snapshot.target, desired.request != snapshot.request {
                DisclosureGroup("Pending signed changes") {
                    LabeledContent("Name", value: desired.name)
                    LabeledContent("Display name", value: desired.displayName)
                    LabeledContent("Picture", value: desired.picture)
                    Text(desired.about)
                    Text(desired.instructions)
                }
            }
            if let session = draft {
                @Bindable var editor = session
                let value = $editor.value
                Group {
                    TextField("Name", text: value.name)
                    TextField("Display name", text: value.displayName)
                    TextField("Picture URL (HTTPS)", text: value.picture)
                    TextField("About", text: value.about, axis: .vertical)
                    Text("Instructions")
                    TextEditor(text: value.instructions).frame(height: 120)
                }.disabled(saving)
                Text("Signing approves these changes on the home Mac. Keep credentials out of all fields.")
                if failed { Text("Could not queue changes. Check the fields and unlock your account.").foregroundStyle(.red) }
                if !session.matches(snapshot) { Text("The host changed. Reopen the editor to review its settings.") }
                HStack {
                    Button("Cancel") { draft = nil }.disabled(saving)
                    Button("Sign and save") {
                        guard !saving, draft === session, session.matches(snapshot) else { return }
                        let edit = session.value
                        saving = true
                        Task {
                            defer { saving = false }
                            do { try await roster.signProfile(edit, scope: scope); draft = nil }
                            catch { failed = true }
                        }
                    }.disabled(saving || (pending && !roster.isHome(snapshot.target)) || !session.matches(snapshot))
                }
            } else {
                LabeledContent("Name", value: snapshot.name)
                LabeledContent("Display name", value: snapshot.displayName)
                if !snapshot.picture.isEmpty { LabeledContent("Picture", value: snapshot.picture) }
                Text(snapshot.about)
                if !snapshot.instructions.isEmpty { Text(snapshot.instructions) }
                Button("Edit") { failed = false; draft = ProfileEditSession(snapshot) }
                    .disabled((pending && !roster.isHome(snapshot.target)) || scope != roster.account || entry.hosts.count != 1)
            }
        }
    }
}

struct MacAccountControls: View {
    @Environment(AppModel.self) private var model
    let entry: OwnedAgentEntry
    let tab: MacAgentTab
    let roster: MacAccountAgents
    let scope: String?
    @State private var failed = false
    @State private var submitting = false
    @State private var folder = ""
    @State private var checkingProvider = false
    @State private var providerNotice = ""
    @State private var confirmAutomatic = false
    @State private var launcher: BYOCLIKind = .claudeCode

    private var key: String { "runtime-" + entry.agent }
    private var snapshot: SignedAgentProfile? { roster.signedProfiles[key] }
    private var pending: Bool {
        roster.waiting.contains(key) || (!roster.expired.contains(key) && roster.desiredProfiles[key].map { $0.request != snapshot?.request } == true)
    }

    private func locked(_ action: SignedAgentProfile.Action) -> Bool {
        guard let snapshot else { return true }
        return pending && !(roster.isHome(snapshot.target) &&
            snapshot.command(action, argument: "", subject: "", sequence: 1).homeEditable)
    }

    private func action(_ title: String, _ action: SignedAgentProfile.Action, argument: String = "", subject: String = "") -> some View {
        Button(title) { submit(action, argument: argument, subject: subject) }
        .disabled(locked(action) || submitting || entry.hosts.count != 1 || roster.account != scope)
    }

    private func submit(_ action: SignedAgentProfile.Action, argument: String, subject: String = "") {
        guard let snapshot, !locked(action), !submitting else { return }
        let edit = snapshot.command(action, argument: argument, subject: subject, sequence: 1)
        submitting = true
        failed = false
        Task {
            defer { submitting = false }
            do { try await roster.signProfile(edit, scope: scope) }
            catch { failed = true }
        }
    }

    @ViewBuilder private func overview(_ snapshot: SignedAgentProfile) -> some View {
        if let runtime = snapshot.runtime {
            LabeledContent("Helper", value: runtime.connection)
            LabeledContent("Enrolled workspaces", value: String(runtime.enrolled))
            LabeledContent("Inference", value: runtime.provider)
            if runtime.desired == "stopped" { action("Start agent", .start) }
            else { action("Stop agent", .stop) }
        }
    }

    @ViewBuilder private func access(_ snapshot: SignedAgentProfile) -> some View {
        if let runtime = snapshot.runtime {
            Text("Folder access").font(.headline)
            ForEach(runtime.folders.keys.sorted(), id: \.self) { path in
                LabeledContent(path, value: runtime.folders[path] ?? "")
                HStack {
                    if runtime.folders[path] != "read_only" {
                        action("Make read only", .folder, argument: "read_only", subject: path)
                    }
                    if runtime.folders[path] == "read_only" {
                        action("Allow changes", .folder, argument: "read_write", subject: path)
                    }
                    action("Remove access", .folder, argument: "remove", subject: path)
                }
            }
            HStack {
                TextField("Absolute folder path on the home Mac", text: $folder).textFieldStyle(.roundedBorder)
                if roster.isHome(snapshot.target) {
                    Button("Choose folder…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.allowsMultipleSelection = false
                        if panel.runModal() == .OK, let url = panel.url { folder = url.path }
                    }
                }
            }
            HStack {
                action("Grant read only", .folder, argument: "read_only", subject: folder)
                action("Grant read and write", .folder, argument: "read_write", subject: folder)
            }.disabled(!folder.hasPrefix("/"))
            Text("Use an existing folder in your home directory. Grant macOS permissions on the home Mac.")
            Section("Workspaces") {
                if let ids = runtime.workspaces {
                    ForEach(ids, id: \.self) { id in
                        let destination = model.enabledWorkspaceEntries.first {
                            $0.boundary.workspaceId == id && $0.boundary.origin == snapshot.target.origin &&
                            $0.boundary.appNpub == snapshot.target.app && $0.connection.id == model.connection?.id
                        }
                        HStack {
                            Text(destination?.workspace.label ?? id)
                            Spacer()
                            if id == snapshot.target.workspace { Text("Management home") }
                            else if let destination, destination.workspace.ownerNpub == destination.boundary.signerNpub {
                                action("Disconnect", .revokeWorkspace, argument: id)
                            }
                        }
                    }
                    if let current = model.selectedWorkspaceBoundary, current.origin == snapshot.target.origin,
                       current.appNpub == snapshot.target.app,
                       let workspace = model.selectedWorkspace, workspace.ownerNpub == current.signerNpub {
                        if ids.contains(current.workspaceId), let connection = model.connection,
                           let npub = AmbulandoCore.NostrKeys.npub(publicKeyHex: snapshot.target.agent) {
                            MacAgentGroups(connection: connection, workspace: workspace, boundary: current,
                                           npub: npub, name: entry.snapshot.name)
                                .id(current.id + npub)
                        } else if current.workspaceId != snapshot.target.workspace {
                            action("Enrol in " + workspace.label, .enrolWorkspace, argument: current.workspaceId)
                        }
                    }
                    Text("To add another workspace, enable it on the host, switch to it and reopen this agent’s Access tab. Disconnect stops agent notifications and keeps workspace membership.").font(.caption)
                } else { Text("Update the host and agent helper to manage workspace access.") }
            }
            LabeledContent("Internet", value: runtime.internet)
            if runtime.expires > 0 {
                LabeledContent("Expires", value: Date(timeIntervalSince1970: Double(runtime.expires)).formatted())
            }
            Menu("Change internet access") {
                action("Off", .internet, argument: "off")
                action("24 hours", .internet, argument: "24h")
                action("7 days", .internet, argument: "7d")
                action("Always", .internet, argument: "always")
            }
            if let home = model.enabledWorkspaceEntries.first(where: {
                $0.connection.id == model.connection?.id && $0.boundary.workspaceId == snapshot.target.workspace &&
                $0.boundary.appNpub == snapshot.target.app && $0.boundary.origin == snapshot.target.origin &&
                $0.workspace.ownerNpub == $0.boundary.signerNpub && $0.boundary.signerNpub == runtime.trusted.first
            }), let store = home.runtime?.store,
               let npub = AmbulandoCore.NostrKeys.npub(publicKeyHex: snapshot.target.agent) {
                MacTrustedAuthors(change: { keys, allow in
                    submit(allow ? .addAuthor : .removeAuthor, argument: keys.joined(separator: ","))
                }, store: store, trusted: runtime.trusted, agentNpub: npub, boundary: home.boundary)
                    .id(home.boundary.id + npub)
                    .disabled(pending || submitting || entry.hosts.count != 1 || roster.account != scope)
            } else {
                Text("Enable the management workspace as its owner to edit trusted authors.")
            }
        }
    }

    @ViewBuilder private func activity(_ snapshot: SignedAgentProfile) -> some View {
        if let runtime = snapshot.runtime {
            if runtime.activity.isEmpty { Text("No recent jobs for this workspace.") }
            ForEach(Array(runtime.activity.indices), id: \.self) { index in
                LabeledContent("Recent job \(index + 1)", value: runtime.activity[index])
            }
        }
    }

    @ViewBuilder private func advanced(_ snapshot: SignedAgentProfile) -> some View {
        if let runtime = snapshot.runtime {
            Text("Default agent directory").font(.headline)
            Text(runtime.defaultDirectory ?? "Unavailable on this host").textSelection(.enabled)
            Menu("Change directory") {
                ForEach(runtime.folders.keys.sorted().filter { runtime.folders[$0] == "read_write" }, id: \.self) { path in
                    action(path, .defaultDirectory, subject: path)
                }
            }.disabled(runtime.defaultDirectory == nil)
            Text("New jobs use this folder and its AGENTS.md. Add writable folders in Access.").font(.caption)
            LabeledContent("Helper version", value: runtime.version + " · " + runtime.build)
            LabeledContent("Provider", value: runtime.provider)
            LabeledContent("Harness", value: runtime.cli)
            LabeledContent("Model", value: runtime.provider == ProviderMode.byoCLISDK.rawValue || runtime.model.isEmpty ? "default" : runtime.model)
            LabeledContent("Pi runtime", value: runtime.piAvailable ? "Available" : "Unavailable")
            LabeledContent("Claude login", value: runtime.claudeAvailable ? "Stored" : "Missing")
            if let limit = runtime.callLimit {
                providerControls(runtime, limit: limit)
                    .disabled(pending || submitting || entry.hosts.count != 1 || roster.account != scope)
            } else {
                Text("Update the home Mac to build 442 or later to edit providers.")
            }
        }
    }

    private func overrideSlot(numes: Bool) -> RouterOverrideSlot? {
        guard let target = snapshot?.target, let scope, scope == model.agentAccount, scope == roster.account,
              let npub = AmbulandoCore.NostrKeys.npub(publicKeyHex: entry.agent),
              roster.localHosts[entry.agent] == target.host, roster.linked.values.contains(npub), let origin = model.connection?.origin,
              origin == target.origin, entry.hosts.count == 1 else { return nil }
        return RouterOverrideSlot(origin: origin, owner: target.owner, agent: entry.agent, numes: numes)
    }

    private func checkRouter(_ mode: ProviderMode) {
        let account = mode == .byoNumes ? roster.numes : roster.router
        guard let scope, scope == roster.account, model.agentAccount == scope,
              let original = snapshot, !checkingProvider, !pending, !submitting,
              let record = account.record, let revision = account.revision, !account.saving else {
            providerNotice = "Wait for account sync and try again."
            return
        }
        checkingProvider = true
        providerNotice = "Testing the saved key…"
        Task {
            defer { checkingProvider = false }
            do {
                let saved = try await record.read()
                guard let slot = overrideSlot(numes: mode == .byoNumes) else {
                    providerNotice = "Test the effective key on the home Mac."
                    return
                }
                let local = try slot.read()
                guard saved.revision == revision, let token = local?.token ?? saved.token else {
                    providerNotice = "Connect a key or refresh the account first."
                    return
                }
                if mode == .byoNumes { _ = try await RouterDirectory.numesModels(token) }
                else { try await RouterDirectory.validate(token) }
                guard let currentSlot = overrideSlot(numes: mode == .byoNumes),
                      try currentSlot.read()?.token == local?.token, roster.account == scope, model.agentAccount == scope,
                      !account.saving, account.revision == revision,
                      snapshot?.request == original.request, snapshot?.target.host == original.target.host,
                      !pending, !submitting, entry.hosts.count == 1 else {
                    providerNotice = "Settings changed. Review them and test again."
                    return
                }
                providerNotice = "Provider key verified. No inference request was made."
            } catch {
                providerNotice = "Could not verify the saved key. Check the connection and credential. Provider unchanged."
            }
        }
    }

    @ViewBuilder private func accountKeys(_ runtime: AmbulandoSyncCrypto.ManagementRuntime) -> some View {
        DisclosureGroup("Manage credentials") {
            ForEach([false, true], id: \.self) { numes in
                RouterKeyControls(numes: numes)
                if let slot = overrideSlot(numes: numes) {
                    AgentRouterOverride(numes: numes, slot: slot, roster: roster, scope: scope, agent: entry.agent)
                        .id(entry.agent + (scope ?? "") + String(numes))
                }
                Button(numes ? "Test effective Numes key" : "Test effective OpenRouter key") {
                    checkRouter(numes ? .byoNumes : .byoOpenRouter)
                }.disabled((numes ? roster.numes : roster.router).revision == nil)
                Divider()
            }
            Text("Claude Code uses the subscription token on the home Mac. Edit it under Advanced → Maintenance on this Mac there.")
        }
        if !providerNotice.isEmpty { Text(providerNotice).font(.callout) }
    }

    @ViewBuilder private func providerControls(_ runtime: AmbulandoSyncCrypto.ManagementRuntime, limit: Int) -> some View {
        Text("Edit agent").font(.headline)
        accountKeys(runtime)
        Text("The home Mac checks the destination credential before switching.").font(.caption)
        HStack {
            action("Numes", .provider, argument: ProviderMode.byoNumes.rawValue)
                .disabled(!runtime.piAvailable || runtime.provider == ProviderMode.byoNumes.rawValue)
            action("OpenRouter", .provider, argument: ProviderMode.byoOpenRouter.rawValue)
                .disabled(!runtime.piAvailable || runtime.provider == ProviderMode.byoOpenRouter.rawValue)
        }
        HStack {
            action("Tinfoil", .provider, argument: ProviderMode.managedTinfoil.rawValue)
                .disabled(!runtime.piAvailable || runtime.provider == ProviderMode.managedTinfoil.rawValue)
            Menu("Use installed CLI") {
                ForEach(runtime.installed, id: \.self) { value in
                    action(BYOCLIKind(rawValue: value)?.title ?? value, .cli, argument: value)
                        .disabled(value == BYOCLIKind.claudeCode.rawValue && !runtime.claudeAvailable)
                }
            }.disabled(runtime.installed.isEmpty || runtime.automatic)
        }
        if !runtime.piAvailable { Text("Install Pi on the home Mac for Numes, OpenRouter or Tinfoil.") }
        if runtime.installed.isEmpty { Text("No supported CLI detected on the home Mac.") }
        if !runtime.claudeAvailable { Text("Claude switching requires verified access on the home Mac.") }
        DisclosureGroup("Custom CLI on the home Mac") {
            Picker("CLI", selection: $launcher) {
                ForEach(BYOCLIKind.allCases, id: \.self) { kind in Text(kind.title).tag(kind) }
            }
            Text("Browse and suggestions use this Mac. Enter the home Mac’s path. Its helper checks the executable before switching.")
            CLIPathEditor(kind: launcher, saved: runtime.cli == launcher.rawValue ? runtime.executablePath : nil) { path in
                submit(.cliPath, argument: path ?? "automatic", subject: launcher.rawValue)
            }.id(launcher.rawValue + (runtime.executablePath ?? ""))
            .disabled(launcher == .claudeCode && !runtime.claudeAvailable)
        }.disabled(runtime.automatic)
        .onAppear { launcher = BYOCLIKind(rawValue: runtime.cli) ?? .claudeCode }
        if runtime.automatic {
            action("Require approvals", .ask)
            Text("Require approvals before switching CLI or executable.")
        }
        if runtime.provider == ProviderMode.byoNumes.rawValue {
            if !runtime.routerAvailable { Text("Connect your Numes key under Manage credentials.") }
            RouterControls(numes: true, localSlot: overrideSlot(numes: true), currentModel: runtime.model) { id, context in
                submit(.routerModel, argument: id, subject: String(context))
            }.id("numes")
        } else if runtime.provider == ProviderMode.byoOpenRouter.rawValue {
            if !runtime.routerAvailable { Text("Waiting for the home Mac to receive OpenRouter account access.") }
            RouterControls(currentModel: runtime.model) { id, context in
                submit(.routerModel, argument: id, subject: String(context))
            }
        } else if runtime.provider == ProviderMode.managedTinfoil.rawValue {
            if runtime.models.isEmpty {
                Text("Waiting for the home Mac to confirm spending access and available models.")
            } else {
                Menu("Change managed model") {
                    ForEach(runtime.models, id: \.self) { value in action(value, .model, argument: value) }
                }
            }
            ManagedCallEditor(value: limit) { submit(.callLimit, argument: String($0)) }.id(limit)
        } else if runtime.provider == ProviderMode.byoCLISDK.rawValue && !runtime.automatic {
            Button("Default Approve All") { confirmAutomatic = true }
                .confirmationDialog("Allow unattended commands in every workspace, including for trusted authors?", isPresented: $confirmAutomatic) {
                    action("Allow unattended commands", .approveAll, argument: "confirm")
                } message: {
                    Text("Installed CLIs can use the network and access files outside granted folders.")
                }
        }
    }

    var body: some View {
        if let snapshot, snapshot.target.host == entry.snapshot.host, snapshot.runtime != nil {
            Section("Home Mac · " + entry.snapshot.machine) {
                ManagementDelivery(key: key, roster: roster)
                LabeledContent("Remote receipt", value: pending ? "Pending" : snapshot.status.capitalized)
                if pending, let request = roster.desiredProfiles[key] {
                    LabeledContent("Waiting for home Mac", value: request.name)
                }
                if failed { Text("Could not apply the change. Check folder permissions, workspace membership and the helper version, then retry.").foregroundStyle(.red) }
                if roster.managementError { Text("Settings sync failed. Check the home Mac and workspace connection, then retry.").foregroundStyle(.orange) }
                if roster.isHome(snapshot.target) {
                    Text("Folder changes apply on this Mac immediately. Signed settings sync in the background.").font(.caption)
                } else if tab != .activity { Text("Signed settings sync through NStack and apply when the home Mac reconnects. Start, stop and workspace commands expire after three minutes.").font(.caption) }
                switch tab {
                case .overview:
                    overview(snapshot)
                    if let runtime = snapshot.runtime, let limit = runtime.callLimit {
                        DisclosureGroup("Edit agent and manage credentials") {
                            providerControls(runtime, limit: limit)
                        }
                    }
                case .access: access(snapshot)
                case .activity: activity(snapshot)
                case .advanced: advanced(snapshot)
                }
            }.disabled(checkingProvider || scope == nil || roster.account != scope || model.agentAccount != scope)
        } else if tab == .access {
            Section("Folder access") {
                Text("Waiting for verified settings. Check that the home Mac helper is running and the workspace is enabled.")
                Button("Retry settings sync") { roster.requestRefresh() }
            }
        }
    }
}

private struct ManagementDelivery: View {
    let key: String
    let roster: MacAccountAgents
    var body: some View {
        if roster.localChanges.contains(key) { Text("Saved on this Mac · sync pending").font(.caption) }
        if roster.managementError || roster.waiting.contains(key) || roster.localChanges.contains(key) ||
            roster.desiredProfiles[key]?.request != nil && roster.desiredProfiles[key]?.request != roster.signedProfiles[key]?.request {
            Button("Retry settings sync") { roster.requestRefresh() }
        }
        if roster.blocked[key] != nil {
            Text("The queued change expired or another edit arrived first. Review the latest host settings before signing again.")
            Button("Discard queued change", role: .destructive) { Task { await roster.discardBlocked(key) } }
        } else if roster.expired.contains(key) {
            Text("No receipt before expiry. Check the home Mac’s latest state before retrying.").foregroundStyle(.orange)
        }
    }
}
