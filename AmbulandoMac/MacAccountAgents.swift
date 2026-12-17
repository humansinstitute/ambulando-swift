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
/// Client: reads `ambulando-agents-v2` (one `p_` desired profile per agent, `s_` host receipts)
/// with `ambulando-agents-v1` as read fallback for hosts that have not moved yet.
/// Host: this Mac publishes `s_` for verified local agents and applies matching `p_` edits locally.
@MainActor @Observable
final class MacAccountAgents {
    private(set) var account: String?
    private(set) var legacy = AgentMailbox.State()
    private(set) var current = AgentMailbox.State()
    /// A v2 read or cache exists for this partition. Without it no edit is offered.
    private(set) var currentKnown = false
    private(set) var entries = [OwnedAgentEntry]()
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
    let router = MacRouterAccount()
    private var refreshRequested = false

    struct Boxes {
        let legacy: AgentMailbox
        let current: AgentMailbox
    }

    func requestRefresh() { refreshRequested = true }

    func run(_ model: AppModel) async {
        router.reset()
        spendingCache = nil
        spendingModel = model
        let token = UUID()
        generation = token
        account = model.agentAccount
        legacy = .init()
        current = .init()
        currentKnown = false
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
        if linked != verified { linked = verified }
        if unbound != available { unbound = available }

        let destinations = locals.filter { $0.0.providerMode == .byoOpenRouter }.map {
            MacRouterAccount.Target(client: $0.1, owner: owner, origin: connection.origin, agent: $0.2)
        }
        await router.refresh(destinations, active: active)
        guard active() else { return }

        // v2 first, so legacy drafts for agents whose host already moved stay local for review.
        var fresh = current
        var known = currentKnown
        var currentFailed = false
        do {
            fresh = try await boxes.current.refresh()
            known = true
        } catch {
            try Task.checkCancellation()
            currentFailed = true
        }
        guard active() else { return }
        let freshLegacy = try await boxes.legacy.refresh(
            deliver: OwnedAgentRoster.legacyDeliverable(current: fresh, currentKnown: known))
        guard active() else { return }
        apply(legacy: freshLegacy, current: fresh, known: known)
        let failed = freshLegacy.deliveryFailed || fresh.deliveryFailed || currentFailed
        if unavailable != failed { unavailable = failed }

        var served = Set<String>()
        for (row, client, key, initial) in locals {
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
        var settings = initial
        if let edit = state.records["e_" + suffix], edit.host == host, edit.agent == key,
           let revision = UInt64(edit.revision), revision > initial.revision {
            // After migration the helper records a rejected receipt instead of applying.
            let command = AgentSettings(name: edit.name, displayName: edit.displayName, about: edit.about,
                                        instructions: edit.instructions, base: edit.base, request: edit.request,
                                        status: edit.status, revision: revision)
            try await identity.requireSigner(npub: connection.signerNpub)
            guard active(), let result = try await client.accountSettings(owner: owner, origin: connection.origin,
                                                                         agent: key, edit: command) else { return }
            settings = result
        }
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
        guard var settings = try await client.accountSettings(owner: owner, origin: connection.origin, agent: key,
                                                              namespace: "v2"), active() else { return }
        let previous = state.records[id]
        if let desired = state.records[AccountAgent.profileKey(agent: key)], desired.spendingRequest == nil, desired.host == host, desired.agent == key,
           let revision = UInt64(desired.revision), revision > settings.revision {
            let command = AgentSettings(name: desired.name, displayName: desired.displayName, about: desired.about,
                                        instructions: desired.instructions, base: desired.base,
                                        request: desired.request, status: desired.status, revision: revision)
            try await identity.requireSigner(npub: connection.signerNpub)
            guard active(), let result = try await client.accountSettings(owner: owner, origin: connection.origin,
                                                                         agent: key, edit: command, namespace: "v2") else { return }
            settings = result
        }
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

    /// Queues a draft for the namespace its entry currently uses. A v2 draft that adopts a
    /// legacy v1 draft removes that legacy draft only after the new one is durable.
    func queue(_ draft: AccountAgent, scope: String?, replacing legacyDraft: AccountAgent? = nil) async throws {
        let v2 = draft.key == draft.profileKey
        guard let account, scope == account, let box = v2 ? currentBox : legacyBox,
              let entry = entries.first(where: { $0.agent == draft.agent }),
              entry.namespace == (v2 ? .v2 : .v1), entry.snapshot.host == draft.host,
              entry.block == nil || (legacyDraft != nil && entry.block == .legacyDraft) else { throw IdentityError.locked }
        try await box.enqueue(draft)
        guard box === (v2 ? currentBox : legacyBox) else { return }
        if v2 { current.queued[draft.key] = draft } else { legacy.queued[draft.key] = draft }
        if let legacyDraft, let legacyBox {
            try await legacyBox.discard(legacyDraft)
            legacy.queued[legacyDraft.key] = nil
        }
        publish()
        refreshRequested = true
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
    @State private var editing: (draft: AccountAgent, replacing: AccountAgent?)?
    @State private var error = false
    private var roster: MacAccountAgents { ui.accountAgents }

    var body: some View {
        if let editing {
            AccountAgentEditor(draft: editing.draft, replacing: editing.replacing, entry: entry, roster: roster,
                               scope: model.agentAccount) { self.editing = nil }
        } else {
            Section("Account profile") {
                header
                if let block = entry.block, block != .waiting {
                    Text(block.rawValue).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if entry.status == .pending {
                    Text("Pending until the host confirms this change. It stays saved if you go offline.")
                        .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                }
                if entry.status == .failed {
                    Text("The host did not apply the last change. Edit to try again.").font(.amb(.footnote)).foregroundStyle(Amb.destructive)
                }
                if error { Text("Could not change this edit.").foregroundStyle(Amb.destructive) }
                if !entry.snapshot.about.isEmpty { Text(entry.snapshot.about) }
                if entry.namespace == .v1 {
                    Text("Shown from the previous record format.").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                }
            }
            if !entry.legacyQueued.isEmpty {
                Section("Earlier edit on this Mac") {
                    ForEach(entry.legacyQueued, id: \.request) { legacy in
                        Text(legacy.displayName.isEmpty ? legacy.name : legacy.displayName)
                        HStack {
                            Button("Review as new edit") {
                                if let draft = try? entry.draft(adopting: legacy) { editing = (draft, legacy) }
                            }
                            Button("Discard", role: .destructive) {
                                Task { do { try await roster.discard(legacy) } catch { self.error = true } }
                            }
                        }
                    }
                }
            }
            if !entry.snapshot.instructions.isEmpty {
                Section("Instructions for new tasks") { Text(entry.snapshot.instructions) }
            }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.title).font(.headline)
                Text(entry.snapshot.machine + " · " + roster.presence(entry, now: now)).font(.amb(.caption))
                if let seen = entry.seen { Text("Last seen \(seen.formatted())").font(.amb(.caption)).foregroundStyle(.secondary) }
            }
            Spacer()
            Text(entry.status.rawValue).font(.amb(.caption).weight(.semibold))
                .foregroundStyle(entry.status == .upToDate ? Amb.mutedForeground : entry.status == .pending ? Amb.warning : Amb.destructive)
                .accessibilityIdentifier("agents.account.status")
            if let queued = entry.queued, entry.status == .conflict {
                Button("Discard local edit") {
                    Task { do { try await roster.discard(queued) } catch { self.error = true } }
                }
            }
            Button(entry.status == .conflict ? "Review" : "Edit") {
                if let draft = try? entry.draft() { editing = (draft, nil) }
            }.disabled(!entry.canEdit || model.agentAccount != roster.account)
                .accessibilityIdentifier("agents.account.edit")
        }
    }
}

private struct AccountAgentEditor: View {
    @State var draft: AccountAgent
    let replacing: AccountAgent?
    let entry: OwnedAgentEntry
    let roster: MacAccountAgents
    let scope: String?
    @Environment(AppModel.self) private var model
    let dismiss: () -> Void
    @State private var failed = false
    @State private var saving = false
    private var conflictingEdit: AccountAgent? {
        guard let desired = entry.desired, entry.status == .conflict else { return nil }
        // The host receipted a conflict, or the edit targeted a host that no longer reports this agent.
        let target = entry.hosts.first { $0.host == desired.host }
        guard target == nil || (target?.status == "conflict" && target?.request == desired.request) else { return nil }
        return desired
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit agent · " + draft.machine).font(.headline)
            if let edit = conflictingEdit, replacing == nil {
                Text("The host changed before your edit arrived. Review the current settings below.")
                Button("Load my conflicting edit") {
                    draft.name = edit.name
                    draft.displayName = edit.displayName
                    draft.about = edit.about
                    draft.instructions = edit.instructions
                }
            }
            TextField("Name", text: $draft.name)
            TextField("Display name", text: $draft.displayName)
            TextField("About", text: $draft.about, axis: .vertical).lineLimit(2...5)
            Text("Instructions for new tasks")
            TextEditor(text: $draft.instructions).frame(height: 160)
            Text("Keep credentials out of these fields. The picture and local settings stay unchanged. Changes apply when the host reconnects.")
                .foregroundStyle(.secondary)
            if failed { Text("Could not save. Remove credentials, check field lengths, unlock the account and check that the host still runs this agent.").foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save changes") {
                    saving = true
                    Task {
                        do { try await roster.queue(draft, scope: scope, replacing: replacing); dismiss() }
                        catch { failed = true; saving = false }
                    }
                }.disabled(saving || scope != model.agentAccount || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("agents.account.save")
            }
        }.padding(8)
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
            let v1Keys = await fixture.keys(.v1)
            try MacThreadRegression.require(v1Keys == [legacySnapshot.id], "No new v1 slots once v2 is served")
            // Old Mac client: writes a v1 edit after migration. It is receipted, not applied.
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
            try MacThreadRegression.require(oldReceipt.records[legacySnapshot.id]?.status == "rejected" &&
                                            oldReceipt.records[legacySnapshot.id]?.request == oldEdit.request &&
                                            oldReceipt.queued.isEmpty, "Old client edit receipted as rejected")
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

        // v2 edit: pending without host, receipt, readback.
        var draft = try entry.draft()
        draft.name = "Test agent"
        draft.instructions = "Synthetic only"
        try await remote.queue(draft, scope: address)
        try MacThreadRegression.require(remote.entries.first?.status == .pending, "Pending immediately, before delivery")
        try await tick(false)
        try await tick(false)
        try MacThreadRegression.require(remote.current.records[draft.key]?.status == "pending" &&
                                        remote.entries.first?.status == .pending, "Pending without host")
        try await tick(true)
        try await tick(false)
        let ack = remote.entries.first
        try MacThreadRegression.require(ack?.status == .upToDate && ack?.snapshot.request == draft.request &&
                                        ack?.snapshot.instructions == draft.instructions, "Host acknowledgement")
        let profile = try await client.profile()
        try MacThreadRegression.require(profile?.name == draft.name, "Helper profile readback")
        // A different editor held the original base across the successful change.
        var stale = try entry.snapshot.pending(after: draft.revision, namespace: .v2)
        stale.name = "Stale"
        try await remote.queue(stale, scope: address)
        try await tick(false)
        try await tick(true)
        try await tick(false)
        let conflict = remote.entries.first
        try MacThreadRegression.require(conflict?.status == .conflict && conflict?.snapshot.request == stale.request &&
                                        conflict?.snapshot.name == draft.name, "Stale editor preserved host changes")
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
