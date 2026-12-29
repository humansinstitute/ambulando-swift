import AmbulandoCore
import AmbulandoLocalAgent
import SwiftUI

@MainActor @Observable
final class MacRouterAccount {
    let numes: Bool
    init(numes: Bool = false) { self.numes = numes }
    private var catalogue = [RouterModel]()
    private var loaded: Date?
    private var advertised: [String: Int] {
        Dictionary(uniqueKeysWithValues: catalogue.prefix(64).map { ($0.id, $0.context_length) })
    }
    struct Target {
        let client: LocalAgentHostClient
        let owner, origin, agent: String

        var numes = false
        func renew(_ shared: String?, revision: UInt64, models: [String: Int]? = nil) async throws {
            let slot = RouterOverrideSlot(origin: origin, owner: owner, agent: agent, numes: numes)
            do {
                let local = try slot.read()
                try await send(local?.token ?? shared, revision: revision, models: local?.models ?? models)
            } catch {
                try await send(nil, revision: revision)
                throw error
            }
        }

        func send(_ key: String?, revision: UInt64, models: [String: Int]? = nil) async throws {
            try await client.grantRouter(owner: owner, origin: origin, agent: agent, revision: revision, token: key, numes: numes, models: models)
        }
    }

    var record: OpenRouterRecord?
    private var targets = [Target]()
    private var generation = UUID()
    private(set) var revision: UInt64?
    private(set) var mask: String?
    private(set) var error: String?
    private(set) var saving = false

    private func revoke(_ list: [Target], revision: UInt64) async -> Bool {
        var confirmed = true
        for target in list {
            do { try await target.send(nil, revision: revision) }
            catch { confirmed = false }
        }
        return confirmed
    }

    private let revokeWarning = "Helper revocation unconfirmed. Reconnect or wait 45 seconds for the previous lease to expire."

    func reset() {
        let old = targets
        let last = revision ?? 0
        generation = UUID()
        catalogue = []
        loaded = nil
        record = nil
        revision = nil
        mask = nil
        error = nil
        saving = false
        targets = []
        let stamp = generation
        Task {
            if !(await revoke(old, revision: last)), generation == stamp { error = revokeWarning }
        }
    }

    func prepareSwitch(_ target: Target, active: () -> Bool) async throws {
        let stamp = generation
        guard !saving, let record, active() else { throw CancellationError() }
        let value = try await record.read()
        guard active(), stamp == generation, !saving, revision == value.revision else { throw CancellationError() }
        if !targets.contains(where: { $0.agent == target.agent }) { targets.append(target) }
        try await target.renew(value.token, revision: value.revision)
    }

    func refresh(_ next: [Target], active: () -> Bool) async {
        guard let record, !saving else { return }
        let stamp = generation
        let previous = targets
        targets = next
        let removed = previous.filter { target in !next.contains(where: { $0.agent == target.agent }) }
        let revoked = await revoke(removed, revision: revision ?? 0)
        do {
            let value = try await record.read()
            guard active(), stamp == generation else { return }
            if numes, revision != value.revision {
                catalogue = []
                loaded = nil
            }
            if numes, let key = value.token, !next.isEmpty, (loaded?.timeIntervalSinceNow ?? -3601) < -3600 {
                let result = try? await RouterDirectory.numesModels(key)
                guard active(), stamp == generation else { return }
                catalogue = result ?? []
                loaded = result == nil ? nil : Date()
            }
            revision = value.revision
            mask = value.token.map { "•••• " + $0.suffix(4) }
            error = revoked ? nil : revokeWarning
            for target in next {
                guard active(), stamp == generation else { return }
                do { try await target.renew(value.token, revision: value.revision, models: numes ? advertised : nil) }
                catch { self.error = "Cannot update the agent helper. Check its version and connection." }
            }
        } catch {
            guard active(), stamp == generation else { return }
            self.error = "Cannot verify provider access. Reconnect and unlock Ambulando."
            if !(await revoke(next, revision: revision ?? 0)), stamp == generation { self.error = revokeWarning }
        }
    }

    func changeOverride(_ slot: RouterOverrideSlot, token: String?, models: [String: Int],
                        active: () -> Bool) async throws {
        guard active(), !saving, let record, let revision,
              let target = targets.first(where: {
                  RouterOverrideSlot(origin: $0.origin, owner: $0.owner, agent: $0.agent, numes: numes).account == slot.account
              }) else { throw CancellationError() }
        saving = true
        generation = UUID()
        let stamp = generation
        defer { if stamp == generation { saving = false } }
        let shared = try await record.read()
        guard active(), generation == stamp, shared.revision == revision else { throw CancellationError() }
        try await slot.commit(token, models: models) {
            try await target.send(token ?? shared.token, revision: revision,
                                  models: token == nil ? (numes ? advertised : nil) : models)
            guard active(), generation == stamp else { throw CancellationError() }
        } rollback: {
            if active(), generation == stamp {
                try await target.renew(shared.token, revision: revision, models: numes ? advertised : nil)
            } else {
                try await target.send(nil, revision: revision)
            }
        }
    }

    func save(_ key: String?, expected: UInt64, active: () -> Bool) async -> Bool {
        guard active(), let record, revision == expected, !saving else { return false }
        saving = true
        generation = UUID()
        let stamp = generation
        defer { if generation == stamp { saving = false } }
        do {
            try await record.replace(key, expected: expected)
            guard active(), generation == stamp else { return false }
            catalogue = []
            loaded = nil
            revision = expected + 1
            mask = key.map { "•••• " + $0.suffix(4) }
            error = nil
            for target in targets {
                guard active(), generation == stamp else { return false }
                do { try await target.renew(key, revision: expected + 1) }
                catch { self.error = "Saved. Waiting for the agent helper to reconnect." }
            }
            return true
        } catch {
            guard generation == stamp else { return false }
            self.error = "Couldn’t confirm this change. Check the synced key before trying again."
            if !(await revoke(targets, revision: expected)), stamp == generation { self.error = revokeWarning }
            return false
        }
    }
}

struct RouterKeyControls: View {
    @Environment(MacUI.self) private var ui
    @Environment(AppModel.self) private var model
    @State private var editing = false
    @State private var removing = false
    @State private var key = ""
    @State private var tested = false
    @State private var testing = false
    @State private var notice = ""
    @State private var expected: UInt64 = 0

    var numes = false
    private var label: String { numes ? "Numes" : "OpenRouter" }
    private var router: MacRouterAccount { numes ? ui.accountAgents.numes : ui.accountAgents.router }
    private var affected: String {
        let local = ui.localAgent.agents.filter {
            ui.accountAgents.linked[$0.id] == $0.agentNpub && $0.providerMode == (numes ? .byoNumes : .byoOpenRouter)
        }.map { $0.name + " · " + $0.deviceName }
        let remote = ui.accountAgents.current.records.values.filter {
            !numes && $0.key == $0.id && $0.usesOpenRouter == true && $0.status != "offline"
        }.map { $0.name + " · " + $0.machine }
        return "Known provider users (local overrides take priority) — " + Set(local + remote).sorted().joined(separator: ", ") +
            ". Offline devices may have other agents. Changes apply when each device reconnects. Revoke old keys separately at \(label)."
    }

    var body: some View {
        LabeledContent("\(label) key", value: router.mask ?? (router.revision == nil ? "Waiting for sync" : "Not connected"))
        if router.mask != nil { Text(affected).font(.caption).foregroundStyle(.secondary) }
        if let error = router.error { Text(error).foregroundStyle(.orange) }
        Text("Ambulando encrypts your key locally. Macs signed in to this server with the same unlocked identity can use it. Keep Ambulando unlocked and connected for background work.")
            .font(.caption).foregroundStyle(.secondary)
        HStack {
            Button(router.mask == nil ? "Connect…" : "Replace key…") {
                expected = router.revision ?? 0
                editing = true
            }
            if router.mask != nil {
                Button("Remove key…", role: .destructive) {
                    expected = router.revision ?? 0
                    removing = true
                }
            }
        }
        .disabled(router.revision == nil || router.saving)
        .confirmationDialog("Remove this key from Ambulando?", isPresented: $removing) {
            Button("Remove key", role: .destructive) { save(nil) }
        } message: { Text(affected) }
        .sheet(isPresented: $editing, onDismiss: { key = ""; tested = false; notice = "" }) {
            VStack(alignment: .leading, spacing: 14) {
                Text(router.mask == nil ? "Connect \(label)" : "Replace \(label) key").font(.title2.bold())
                if !numes { Text("Prompts and context go to OpenRouter and the chosen model provider. Their retention policies may differ from Tinfoil. OpenRouter bills you directly.") }
                if router.mask != nil { Text(affected).font(.callout) }
                SecureField("\(label) API key", text: $key)
                    .onChange(of: key) { tested = false; notice = "" }
                    .disabled(testing || router.saving)
                Text(notice).font(.callout)
                if router.revision != expected { Text("The synced key changed. Close and review it before continuing.") }
                HStack {
                    Button("Cancel") { editing = false }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(testing ? "Testing…" : "Test key") {
                        let input = key
                        testing = true
                        Task {
                            defer { testing = false }
                            do {
                                if numes { _ = try await RouterDirectory.numesModels(input) }
                                else { try await RouterDirectory.validate(input) }
                                guard editing, key == input else { return }
                                tested = true
                                notice = "Key verified. No inference request was made."
                            } catch LocalAgentError.message(let message) { notice = message }
                            catch { notice = "Couldn’t verify the key. Check your connection and try again." }
                        }
                    }.disabled(key.isEmpty || testing)
                    Button(router.mask == nil ? "Connect" : "Replace") { save(key) }
                        .disabled(!tested || testing || router.revision != expected)
                        .buttonStyle(.borderedProminent)
                }.disabled(router.saving)
            }.padding(24).frame(width: 480)
        }
    }

    private func save(_ value: String?) {
        let account = model.agentAccount
        let revision = expected
        Task {
            let ok = await router.save(value, expected: revision) {
                account != nil && model.agentAccount == account && ui.accountAgents.account == account
            }
            ui.accountAgents.requestRefresh()
            if ok { editing = false }
            else { notice = "Couldn’t confirm the update. Close and review the synced key." }
        }
    }
}

struct RouterControls: View {
    @Environment(MacUI.self) private var ui
    var numes = false
    private var label: String { numes ? "Numes" : "OpenRouter" }
    @Environment(AppModel.self) private var model
    var localSlot: RouterOverrideSlot? = nil
    let currentModel: String
    let select: (String, Int) -> Void
    @State private var query = ""
    @State private var models = [RouterModel]()
    @State private var recent = [String]()
    @State private var choice: RouterModel?
    @State private var refresh = 0
    @State private var error = false
    private var historyKey: String { label + ".recent." + (model.agentAccount ?? "") }
    private var matches: [RouterModel] {
        let filtered = models.filter {
            query.isEmpty || ($0.name + " " + $0.id + " " + $0.details).localizedCaseInsensitiveContains(query)
        }
        return recent.compactMap { id in filtered.first { $0.id == id } } + filtered.filter { !recent.contains($0.id) }
    }

    var body: some View {
        LabeledContent("Model", value: currentModel)
        TextField("Search model, provider, ID, tools or vision", text: $query)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(matches) { item in
                    Button {
                        choice = item
                    } label: {
                        VStack(alignment: .leading) {
                            Text(item.name + (recent.contains(item.id) ? " · Recent" : "")).bold()
                            Text(item.id).foregroundStyle(.secondary)
                            Text(item.details).font(.caption)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                if matches.isEmpty { Text(models.isEmpty ? "No cached models" : "No matching models") }
            }
        }.frame(height: 195)
        .task(id: refresh) {
            recent = UserDefaults.standard.stringArray(forKey: historyKey) ?? []
            if numes {
                do {
                    if let local = try localSlot?.read() {
                        models = try await RouterDirectory.numesModels(local.token)
                        error = false
                        return
                    }
                    guard let record = ui.accountAgents.numes.record, let token = try await record.read().token else {
                        models = []
                        error = true
                        return
                    }
                    models = try await RouterDirectory.numesModels(token)
                    error = false
                } catch { self.error = true }
                return
            }
            models = await RouterDirectory.shared.cached()
            do {
                models = try await RouterDirectory.shared.refresh(force: refresh > 0)
                error = false
            } catch { self.error = true }
        }
        .confirmationDialog("Change the model for the next request?", isPresented: Binding(
            get: { choice != nil }, set: { if !$0 { choice = nil } }), presenting: choice) { item in
                Button("Use " + item.id) {
                    select(item.id, item.context_length)
                    recent = [item.id] + recent.filter { $0 != item.id }.prefix(4)
                    UserDefaults.standard.set(recent, forKey: historyKey)
                }
            }
        if error { Text("Catalogue refresh failed. Your saved model is unchanged.") }
        Button("Refresh models") { refresh += 1 }
        LabeledContent("Billed by", value: "\(label) · Your credits")
    }
}

struct AgentRouterOverride: View {
    @Environment(AppModel.self) private var model
    let numes: Bool
    let slot: RouterOverrideSlot
    let roster: MacAccountAgents
    let scope: String?
    let agent: String
    @State private var draft = ""
    @State private var stored = false
    @State private var busy = false
    @State private var notice = ""
    @State private var confirm = false

    private var authorized: Bool {
        guard let scope, model.agentAccount == scope, roster.account == scope,
              let npub = AmbulandoCore.NostrKeys.npub(publicKeyHex: agent) else { return false }
        return roster.linked.values.contains(npub)
    }

    var body: some View {
        DisclosureGroup(stored ? "Agent override active on this Mac" : "Override for this agent on this Mac") {
            Text("The local key takes priority over the shared key. Changing credentials can interrupt running jobs.")
            SecureField(numes ? "Private Numes key" : "Private OpenRouter key", text: $draft)
            Button("Test and save override") {
                let input = draft
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        var models = [String: Int]()
                        if numes {
                            let catalogue = try await RouterDirectory.numesModels(input)
                            for item in catalogue.prefix(64) { models[item.id] = item.context_length }
                        } else { try await RouterDirectory.validate(input) }
                        guard authorized, draft == input else { return }
                        try await (numes ? roster.numes : roster.router).changeOverride(slot, token: input, models: models) { authorized && draft == input }
                        draft = ""
                        stored = true
                        notice = "Verified and accepted by the helper."
                        roster.requestRefresh()
                    } catch let failure as RouterOverrideSlot.RecoveryError { notice = failure.localizedDescription } catch { notice = "Could not verify or apply this key. Check the home helper connection." }
                }
            }.disabled(draft.isEmpty)
            if stored {
                Button("Remove override…", role: .destructive) { confirm = true }
                    .confirmationDialog("Return to shared credentials?", isPresented: $confirm) {
                        Button("Remove local override", role: .destructive) {
                            guard authorized else { return }
                            busy = true
                            Task {
                                defer { busy = false }
                                do {
                                    try await (numes ? roster.numes : roster.router).changeOverride(slot, token: nil, models: [:]) { authorized }
                                    stored = false
                                    notice = "Override removed."
                                    roster.requestRefresh()
                                } catch let failure as RouterOverrideSlot.RecoveryError { notice = failure.localizedDescription } catch { notice = "Could not remove the override." }
                            }
                        }
                    } message: { Text("Without a shared key, this agent cannot use the provider.") }
            }
            Text(notice).font(.caption)
        }
        .disabled(busy || !authorized)
        .task {
            guard authorized else { return }
            do { stored = try slot.read() != nil }
            catch { notice = "Could not check the local Keychain." }
        }
        .onDisappear { draft = "" }
    }
}
