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

@MainActor @Observable
final class MacAccountAgents {
    private(set) var account: String?
    private(set) var state = AgentMailbox.State()
    private(set) var linked = [String: String]()
    private(set) var unbound = [String: String]()
    private(set) var unavailable = false
    enum Verification: Equatable {
        case checking, unavailable, failed, verified
    }
    private(set) var verification = Verification.checking
    private var mailbox: AgentMailbox?
    private var generation = UUID()
    private var refreshRequested = false

    func requestRefresh() { refreshRequested = true }

    func run(_ model: AppModel) async {
        let token = UUID()
        generation = token
        account = model.agentAccount
        state = .init()
        linked = [:]
        unbound = [:]
        mailbox = nil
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
        let box = AgentMailbox(origin: origin, owner: owner, identity: sync.identity, transport: sync.transport)
        mailbox = box
        if let cached = try? await box.cached(), active() { state = cached }
        var nextBeat = Date.distantPast
        while active() {
            refreshRequested = false
            do {
                let heartbeat = Date() >= nextBeat
                let descriptor = model.fixture == nil ? MacLocalAgentBridge.loadDescriptor() : nil
                try await poll(box, identity: sync.identity, owner: owner, connection: connection,
                               descriptor: descriptor, heartbeat: heartbeat, active: active)
                if heartbeat { nextBeat = Date().addingTimeInterval(60) }
            } catch {
                guard active() else { return }
                unavailable = true
            }
            for _ in 0..<15 where active() && !refreshRequested { try? await Task.sleep(for: .seconds(1)) }
        }
    }

    private func poll(_ box: AgentMailbox, identity: IdentityService, owner: String, connection: ConnectionRecord,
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
        if let descriptor {
            let helper = LocalAgentHostClient(descriptor: descriptor)
            let rows: [LocalAgentSummary]
            do {
                if let readRows { rows = try await readRows(helper) }
                else { rows = try await helper.agents() }
                result = .verified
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
        let fresh = try await box.refresh()
        guard active() else { return }
        // Account records are immutable at a given server revision. Local drafts
        // can share a revision, so include the request identifier as well.
        if state.records.mapValues(\.revision) != fresh.records.mapValues(\.revision) ||
            state.queued.mapValues(\.request) != fresh.queued.mapValues(\.request) ||
            state.seen != fresh.seen || state.deliveryFailed != fresh.deliveryFailed {
            state = fresh
        }
        if unavailable != fresh.deliveryFailed { unavailable = fresh.deliveryFailed }
        for (row, client, key, initial) in locals {
            guard active() else { return }
            let host = AmbulandoCore.SHA256Hex.of(row.deviceId)
            let suffix = String(AmbulandoCore.SHA256Hex.of(host + key).prefix(60))
            let previous = fresh.records["s_" + suffix]
            var settings = initial
            if let edit = fresh.records["e_" + suffix], edit.host == host, edit.agent == key,
               let revision = UInt64(edit.revision), revision > initial.revision {
                let command = AgentSettings(name: edit.name, displayName: edit.displayName, about: edit.about,
                                            instructions: edit.instructions, base: edit.base, request: edit.request,
                                            status: edit.status, revision: revision)
                try await identity.requireSigner(npub: connection.signerNpub)
                guard active(), let result = try await client.accountSettings(owner: owner, origin: connection.origin,
                                                                             agent: key, edit: command) else { continue }
                settings = result
            }
            guard active(), heartbeat || previouslyLinked[row.id] != row.agentNpub || previous?.base != settings.base || previous?.request != settings.request else { continue }
            var snapshot = AccountAgent(owner: owner, host: host, agent: key, machine: row.deviceName,
                                        name: settings.name.isEmpty ? row.name : settings.name,
                                        displayName: settings.displayName, about: settings.about,
                                        instructions: settings.instructions, base: settings.base,
                                        status: settings.status, request: settings.request)
            snapshot.revision = try AccountAgent.next(previous?.revision ?? "0")
            do { try await box.put(snapshot) }
            catch {
                guard active() else { return }
                unavailable = true
                continue
            }
            guard active() else { return }
            state.records[snapshot.id] = snapshot
            state.seen[snapshot.id] = Date()
        }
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

    func queue(_ draft: AccountAgent, scope: String?) async throws {
        guard let mailbox, let account, scope == account else { throw IdentityError.locked }
        try await mailbox.enqueue(draft)
        guard self.mailbox === mailbox else { return }
        state.queued[draft.key] = draft
        refreshRequested = true
    }

    func discard(_ draft: AccountAgent) async throws {
        guard let mailbox else { throw IdentityError.locked }
        try await mailbox.discard(draft)
        guard self.mailbox === mailbox else { return }
        state.queued[draft.key] = nil
        refreshRequested = true
    }
}

struct MacAccountAgentsSection: View {
    @Environment(MacUI.self) private var ui
    var now = Date()
    var query = ""
    var selected: MacAgentSelection.Source?
    var select: (MacAgentSelection.Source) -> Void = { _ in }
    private var roster: MacAccountAgents { ui.accountAgents }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("My agents").font(.headline)
            if roster.unavailable {
                Text("Sync unavailable. Saved changes stay on this Mac until reconnection.").foregroundStyle(.secondary)
            }
            ForEach(roster.snapshots.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.machine.localizedCaseInsensitiveContains(query) }) { item in
                Button { select(.account(item.id)) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title).font(.headline)
                        Text(item.machine + " · " + roster.presence(item, now: now)).font(.caption).foregroundStyle(.secondary)
                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(selected == .account(item.id) ? Amb.selectedFill : Amb.card, in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }
}

extension AccountAgent {
    var title: String { displayName.isEmpty ? name : displayName }
}

extension MacAccountAgents {
    var snapshots: [AccountAgent] {
        state.records.values.filter { $0.key == $0.id }.sorted { $0.title < $1.title }
    }

    func presence(_ value: AccountAgent, now: Date) -> String {
        value.status == "offline" || (state.seen[value.id]?.timeIntervalSince(now) ?? -181) < -180 ? "Offline" : "Online"
    }
}

struct MacAccountAgentDetail: View {
    @Environment(MacUI.self) private var ui
    @Environment(AppModel.self) private var model
    let value: AccountAgent
    var now = Date()
    @State private var editing: AccountAgent?
    @State private var error = false
    private var roster: MacAccountAgents { ui.accountAgents }

    var body: some View {
        if let editing {
            AccountAgentEditor(draft: editing, roster: roster, scope: model.agentAccount) { self.editing = nil }
        } else {
            row(value, now: now)
            if error { Text("Could not discard this edit.").foregroundStyle(.red) }
            if !value.about.isEmpty { Text(value.about) }
            if !value.instructions.isEmpty { Section("Instructions for new tasks") { Text(value.instructions) } }
        }
    }

    private func row(_ value: AccountAgent, now: Date) -> some View {
        let state = roster.state
        let seen = state.seen[value.id]
        let queued = state.queued[value.editKey]
        let remote = state.records[value.editKey]
        let edit = queued ?? remote
        let waiting = edit != nil && edit?.request != value.request
        let collision = queued != nil && remote != nil && queued?.request != remote?.request &&
            (UInt64(queued?.revision ?? "") ?? 0) <= (UInt64(remote?.revision ?? "") ?? 0)
        let status = collision ? "conflict" : waiting ? "pending" : value.status
        return HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(value.displayName.isEmpty ? value.name : value.displayName).font(.headline)
                Text(value.machine + " · " + roster.presence(value, now: now))
                if let seen { Text("Last seen \(seen.formatted())").foregroundStyle(.secondary) }
            }
            Spacer()
            if !["online","offline"].contains(status) { Text(status.capitalized).bold() }
            if collision, let queued {
                Button("Discard local edit") {
                    Task { do { try await roster.discard(queued) } catch { self.error = true } }
                }
            }
            Button(status == "conflict" ? "Review" : "Edit") {
                editing = try? value.pending(after: remote?.revision ?? "0")
            }.disabled(waiting || queued != nil)
        }.padding(12).background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusPanel))
    }
}

private struct AccountAgentEditor: View {
    @State var draft: AccountAgent
    let roster: MacAccountAgents
    let scope: String?
    @Environment(AppModel.self) private var model
    let dismiss: () -> Void
    @State private var failed = false
    @State private var saving = false
    private var conflictingEdit: AccountAgent? {
        guard let snapshot = roster.state.records[draft.id], snapshot.status == "conflict",
              let edit = roster.state.records[draft.editKey], edit.request == snapshot.request else { return nil }
        return edit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit agent · " + draft.machine).font(.headline)
            if let edit = conflictingEdit {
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
            Text("Keep credentials out of these fields. Changes apply when the host reconnects.").foregroundStyle(.secondary)
            if failed { Text("Could not save. Remove credentials, check field lengths and unlock the account.").foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save changes") {
                    saving = true
                    Task {
                        do { try await roster.queue(draft, scope: scope); dismiss() }
                        catch { failed = true; saving = false }
                    }
                }.disabled(saving || scope != model.agentAccount || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(8)
    }
}

#if DEBUG
/// Offline fixture for the account editor regression. Only accepts the disposable test origin.
private actor AgentMailboxFixture: HTTPTransport {
    private var records = [String: [String: String]]()

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, url.host == "agents.invalid",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else { throw URLError(.badURL) }
        guard let body = request.httpBody else {
            return (try JSONEncoder().encode(["items": Array(records.values)]), response)
        }
        let input = try JSONDecoder().decode([String: String].self, from: body)
        let key = url.lastPathComponent
        let revision = records[key]?["revision"] ?? "0"
        guard input["expected_revision"] == revision, let ciphertext = input["ciphertext"] else {
            throw URLError(.badServerResponse)
        }
        let record = ["key": key, "revision": try AccountAgent.next(revision),
                      "ciphertext": ciphertext, "updated_at": Date().ISO8601Format()]
        records[key] = record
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
        let transport: any HTTPTransport = offline ? AgentMailboxFixture() : URLSessionTransport()
        guard let address = endpoint,
              let npub = AmbulandoCore.NostrKeys.npub(publicKeyHex: owner),
              let agent = AmbulandoCore.NostrKeys.publicKeyHex(npub: descriptor.agentNpub) else { throw IdentityError.locked }
        let origin = try TowerOrigin(address)
        let connection = ConnectionRecord(origin: origin, signerNpub: npub, towerNpub: nil)
        let client = LocalAgentHostClient(descriptor: descriptor).scoped(to: "primary")
        _ = try await client.accountSettings(owner: owner, origin: address, agent: agent, link: true)
        let host = MacAccountAgents()
        let remote = ui.accountAgents
        let hostBox = AgentMailbox(origin: origin, owner: owner, identity: identity, transport: transport, root: root)
        let remoteBox = AgentMailbox(origin: origin, owner: owner, identity: identity, transport: transport,
                                     root: root.appendingPathComponent("remote"))
        remote.account = address
        remote.mailbox = remoteBox
        func tick(_ local: Bool) async throws {
            try await (local ? host : remote).poll(local ? hostBox : remoteBox, identity: identity, owner: owner,
                connection: connection, descriptor: local ? descriptor : nil, heartbeat: true, active: { true })
        }
        try await tick(true)
        try await tick(false)
        guard let snapshot = remote.state.records.values.first else { throw IdentityError.locked }
        if offline {
            // A stale descriptor must not authorize an empty account or suppress remote records.
            let stale = HostControlEndpointDescriptor(version: descriptor.version, port: descriptor.port,
                token: UUID().uuidString, pid: descriptor.pid, agentNpub: descriptor.agentNpub)
            try await host.poll(hostBox, identity: identity, owner: owner, connection: connection,
                                descriptor: stale, heartbeat: false, active: { true })
            try MacThreadRegression.require(host.verification == .unavailable && host.linked.isEmpty && !host.snapshots.isEmpty,
                                            "Distinguish failed verification from an empty helper")
            try await host.poll(hostBox, identity: identity, owner: owner, connection: connection,
                                descriptor: nil, heartbeat: false, active: { true })
            try MacThreadRegression.require(host.verification == .unavailable, "Missing descriptor is not an empty roster")
            try await host.poll(hostBox, identity: identity, owner: owner, connection: connection,
                                descriptor: descriptor, heartbeat: false, active: { true }, readRows: { _ in [] })
            try MacThreadRegression.require(host.verification == .verified && host.linked.isEmpty && host.unbound.isEmpty,
                                            "Successful empty helper read")
            try await host.poll(hostBox, identity: identity, owner: owner, connection: connection,
                                descriptor: descriptor, heartbeat: false, active: { true }, readRows: { helper in
                var rows = try await helper.agents()
                rows[0].agentNpub = "invalid"
                return rows
            })
            try MacThreadRegression.require(host.verification == .failed && host.linked.isEmpty && host.unbound.isEmpty,
                                            "Invalid identity must not become linkable")
            try await tick(true)
            try MacThreadRegression.require(host.verification == .verified && host.linked["primary"] == descriptor.agentNpub,
                                            "Reconnect the verified local identity")
            try await tick(false)
            let bridge = ui.localAgent
            await bridge.readEndpoint(descriptor)
            try MacThreadRegression.require(bridge.reachability == .connected && bridge.agents.count == 1,
                                            "Read isolated helper")
            let columns = MacAgentsColumns {
                ScrollView { MacAccountAgentsSection() }
            } detail: {
                ScrollView { MacAccountAgentDetail(value: snapshot) }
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
                _ = remote.state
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
        let view = NSHostingView(rootView: MacAccountAgentsSection().environment(ui).environment(model).frame(width: 640))
        try MacThreadRegression.require(view.fittingSize.height > 40, "Agent roster rendered")
        let detail = NSHostingView(rootView: MacAccountAgentDetail(value: snapshot).environment(ui).environment(model).frame(width: 390))
        try MacThreadRegression.require(detail.fittingSize.height > 40, "Inline account detail rendered")
        var draft = try snapshot.pending(after: "0")
        draft.name = "Test agent"
        draft.instructions = "Synthetic only"
        try await remote.queue(draft, scope: address)
        try await tick(false)
        try await tick(false)
        try MacThreadRegression.require(remote.state.records[draft.key]?.status == "pending", "Pending without host")
        try await tick(true)
        try await tick(false)
        let ack = remote.state.records[snapshot.id]
        try MacThreadRegression.require(ack?.status == "applied" && ack?.request == draft.request &&
                                        ack?.instructions == draft.instructions, "Host acknowledgement")
        let profile = try await client.profile()
        try MacThreadRegression.require(profile?.name == draft.name, "Helper profile readback")
        // A different editor held the original base across the successful change.
        var stale = try snapshot.pending(after: draft.revision)
        stale.name = "Stale"
        try await remote.queue(stale, scope: address)
        try await tick(false)
        try await tick(true)
        try await tick(false)
        let conflict = remote.state.records[snapshot.id]
        try MacThreadRegression.require(conflict?.status == "conflict" && conflict?.request == stale.request &&
                                        conflict?.name == draft.name, "Stale editor preserved host changes")
        await registry.shutdownAll()
        await remote.run(model)
        try MacThreadRegression.require(remote.state.records.isEmpty, "Sign out clears records")
    }
}
#endif
