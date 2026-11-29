import AmbulandoCore
import SwiftUI

/// Chat avatars are identity controls, including initials, failed images and pending messages.
/// Keep the recorded key separate from labels; never substitute the viewer or a mention target.
struct ChatProfileAvatar: View {
    let person: PersonDisplay
    let workspace: WorkspaceRecord?
    let sourceId: String
    @Environment(AppModel.self) private var model
    @State private var reference: ChatProfileReference?

    var body: some View {
        Button {
            guard let workspace, model.selectedWorkspaceId == workspace.id, model.isUnlocked, let connection = model.connection else { return }
            reference = ChatProfileReference(connectionId: connection.id, workspace: workspace, person: person)
        } label: {
            PersonAvatar(person: person).accessibilityHidden(true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Profile for " + person.name)
        .accessibilityIdentifier("chat.avatar." + person.npub)
        .sheet(item: $reference) { ChatProfileCard(reference: $0) }
        .onChange(of: sourceId) { reference = nil }
        .onChange(of: person.npub) { reference = nil }
        .onChange(of: workspace?.id) { reference = nil }
        .onChange(of: model.selectedWorkspaceId) { reference = nil }
        .onChange(of: model.connection?.id) { reference = nil }
        .onChange(of: model.isUnlocked) { reference = nil }
    }
}

struct ChatProfileReference: Identifiable {
    let connectionId: String
    let workspace: WorkspaceRecord
    let person: PersonDisplay
    var id: String { connectionId + ":" + workspace.id + ":" + person.npub }
}

private struct ChatProfileSnapshot: Sendable, Equatable {
    var people = PeopleDirectory()
    var profile: ProfileRecord?
}

/// Reads existing local caches only. Public profile refresh and avatar privacy policy remain with AppModel.
struct ChatProfileCard: View {
    let reference: ChatProfileReference
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot = LiveQuery(initial: ChatProfileSnapshot())
    @State private var copied = false

    private var current: Bool {
        model.connection?.id == reference.connectionId && model.selectedWorkspaceId == reference.workspace.id && model.isUnlocked
    }
    private var person: PersonDisplay {
        snapshot.value.people.person(reference.person.npub, senderLabel: reference.person.name)
    }
    private var validKey: Bool { NostrKeys.isValidNpub(reference.person.npub) }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                if current {
                    HStack(spacing: 12) {
                        PersonAvatar(person: snapshot.loaded ? person : reference.person, size: 48)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(snapshot.loaded ? person.name : reference.person.name).font(.amb(.title2).weight(.semibold))
                                .accessibilityIdentifier("chat.profile.name")
                            Text(snapshot.value.people.isAgent(reference.person.npub) ? "Agent" : "Person")
                                .font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground)
                            if let nip05 = snapshot.value.profile?.nip05 { Text(nip05).textSelection(.enabled) }
                        }
                    }
                    if snapshot.loaded && snapshot.value.profile == nil {
                        Text("No cached Nostr profile. You can still open the profile or copy this identity.")
                            .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                    }
                    Text(validKey ? reference.person.npub : "Sender public identity unavailable")
                        .font(.amb(.caption)).textSelection(.enabled).accessibilityIdentifier("chat.profile.npub")
                    HStack {
                        Button(copied ? "Copied" : "Copy npub") {
                            guard current, validKey else { return }
                            Pasteboard.copy(reference.person.npub); copied = true
                        }.disabled(!validKey).accessibilityIdentifier("chat.profile.copy")
                        Button("Open Nostr profile") {
                            guard current, validKey else { return }
                            model.browser.open(URL(string: "https://njump.me/" + reference.person.npub))
                            dismiss()
                        }.disabled(!validKey).accessibilityIdentifier("chat.profile.open")
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(20).frame(minWidth: 280, idealWidth: 440, minHeight: 220)
            .navigationTitle("Profile").inlineTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }.accessibilityIdentifier("chat.profile.done")
            } }
        }
        .accessibilityIdentifier("chat.profile")
        .onChange(of: current) { if !current { dismiss() } }
        .task(id: reference.id) {
            guard current, let store = model.store else { return }
            let workspaceId = reference.workspace.id, connectionId = reference.connectionId, npub = reference.person.npub
            snapshot.start(store: store, matches: {
                ($0.workspaceId == workspaceId && [.members, .agents, .access].contains($0.table)) || $0.table == .profiles
            }) {
                async let people = store.reader.people(connectionId: connectionId, workspaceId: workspaceId)
                let profile = try await store.reader.profiles(connectionId: connectionId).first { $0.npub == npub && $0.status == .found }
                return ChatProfileSnapshot(people: try await people, profile: profile)
            }
        }
    }
}
