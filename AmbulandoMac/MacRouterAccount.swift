import AmbulandoCore
import AmbulandoLocalAgent
import SwiftUI

@MainActor @Observable
final class MacRouterAccount {
    struct Target {
        let client: LocalAgentHostClient
        let owner, origin, agent: String

        func send(_ key: String?, revision: UInt64) async throws {
            try await client.grantRouter(owner: owner, origin: origin, agent: agent, revision: revision, token: key)
        }
    }

    var record: OpenRouterRecord?
    private var targets = [Target]()
    private var generation = UUID()
    private(set) var revision: UInt64?
    private(set) var mask: String?
    private(set) var error: String?
    private(set) var saving = false

    func reset() {
        let old = targets
        let last = revision ?? 0
        generation = UUID()
        record = nil
        revision = nil
        mask = nil
        error = nil
        saving = false
        targets = []
        Task { for target in old { try? await target.send(nil, revision: last) } }
    }

    func refresh(_ next: [Target], active: () -> Bool) async {
        guard let record, !saving else { return }
        let stamp = generation
        let previous = targets
        targets = next
        for target in previous where !next.contains(where: { $0.agent == target.agent }) {
            try? await target.send(nil, revision: revision ?? 0)
        }
        do {
            let value = try await record.read()
            guard active(), stamp == generation else { return }
            revision = value.revision
            mask = value.token.map { "•••• " + $0.suffix(4) }
            error = nil
            for target in next {
                guard active(), stamp == generation else { return }
                do { try await target.send(value.token, revision: value.revision) }
                catch { self.error = "Cannot update the agent helper. Check its version and connection." }
            }
        } catch {
            guard active(), stamp == generation else { return }
            self.error = "Cannot verify OpenRouter access. Reconnect and unlock Ambulando."
            for target in next { try? await target.send(nil, revision: revision ?? 0) }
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
            revision = expected + 1
            mask = key.map { "•••• " + $0.suffix(4) }
            error = nil
            for target in targets {
                guard active(), generation == stamp else { return false }
                do { try await target.send(key, revision: expected + 1) }
                catch { self.error = "Saved. Waiting for the agent helper to reconnect." }
            }
            return true
        } catch {
            guard generation == stamp else { return false }
            self.error = "Couldn’t confirm this change. Check the synced key before trying again."
            for target in targets { try? await target.send(nil, revision: expected) }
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

    private var router: MacRouterAccount { ui.accountAgents.router }
    private var affected: String {
        let local = ui.localAgent.agents.filter {
            ui.accountAgents.linked[$0.id] == $0.agentNpub && $0.providerMode == .byoOpenRouter
        }.map { $0.name + " · " + $0.deviceName }
        let remote = ui.accountAgents.current.records.values.filter {
            $0.key == $0.id && $0.usesOpenRouter == true && $0.status != "offline"
        }.map { $0.name + " · " + $0.machine }
        return "Known agents using this key — " + Set(local + remote).sorted().joined(separator: ", ") +
            ". Offline devices may have other agents. Changes apply when each device reconnects. Revoke old keys separately at OpenRouter."
    }

    var body: some View {
        LabeledContent("OpenRouter key", value: router.mask ?? (router.revision == nil ? "Waiting for sync" : "Not connected"))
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
                Text(router.mask == nil ? "Connect OpenRouter" : "Replace OpenRouter key").font(.title2.bold())
                Text("Prompts and context go to OpenRouter and the chosen model provider. Their retention policies may differ from Tinfoil. OpenRouter bills you directly.")
                if router.mask != nil { Text(affected).font(.callout) }
                SecureField("OpenRouter API key", text: $key)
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
                                try await RouterDirectory.validate(input)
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
    @Environment(AppModel.self) private var model
    let state: LocalAgentStateSnapshot
    @State private var query = ""
    @State private var models = [RouterModel]()
    @State private var recent = [String]()
    @State private var choice: RouterModel?
    @State private var refresh = 0
    @State private var error = false
    private var historyKey: String { "router.recent." + (model.agentAccount ?? "") }
    private var matches: [RouterModel] {
        let filtered = models.filter {
            query.isEmpty || ($0.name + " " + $0.id + " " + $0.details).localizedCaseInsensitiveContains(query)
        }
        return recent.compactMap { id in filtered.first { $0.id == id } } + filtered.filter { !recent.contains($0.id) }
    }

    var body: some View {
        LabeledContent("Model", value: state.provider.modelId)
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
            models = await RouterDirectory.shared.cached()
            do {
                models = try await RouterDirectory.shared.refresh(force: refresh > 0)
                error = false
            } catch { self.error = true }
        }
        .confirmationDialog("Change the model for the next request?", isPresented: Binding(
            get: { choice != nil }, set: { if !$0 { choice = nil } }), presenting: choice) { item in
                Button("Use " + item.id) {
                    var updated = state.provider
                    updated.modelId = item.id
                    updated.routerContext = item.context_length
                    let history = historyKey
                    Task {
                        await ui.localAgent.setProvider(updated, for: state.health.agentNpub)
                        guard ui.localAgent.state?.provider == updated, historyKey == history else { return }
                        recent = [item.id] + recent.filter { $0 != item.id }.prefix(4)
                        UserDefaults.standard.set(recent, forKey: history)
                    }
                }
            }
        if error { Text("Catalogue refresh failed. Your saved model is unchanged.") }
        Button("Refresh models") { refresh += 1 }
        LabeledContent("Billed by", value: "OpenRouter · Your credits")
        RouterKeyControls()
        if state.openRouterKeyStored {
            Text("This agent has an unused legacy key on this Mac. Connect your identity above to resume.")
            Button("Delete unused local key", role: .destructive) { Task { await ui.localAgent.clearOpenRouterKey() } }
        }
    }
}
