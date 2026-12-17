import Foundation

/// Solo resolves the existing singleton-viewer DM; labels never establish channel identity.
public enum SelfDeckNavigation {
    static func personalBoard(_ channels: [ChannelRecord], workspace: String, viewer: String) -> ChannelRecord? {
        let matches = channels.filter { channel in
            guard channel.workspaceId == workspace, channel.kind == "dm",
                  let row = try? JSONSerialization.jsonObject(with: channel.raw) as? [String: Any],
                  row["archived_at"] as? String == nil, row["deleted_at"] as? String == nil,
                  row["is_archived"] as? Bool != true,
                  !["deleted", "archived"].contains(row["record_state"] as? String ?? "") else { return false }
            return row["participant_npubs"] as? [String] == [viewer]
        }
        return matches.count == 1 ? matches[0] : nil
    }

    static func available(_ raw: Data) -> Bool {
        guard let row = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return false }
        return row["deleted_at"] as? String == nil && row["archived_at"] as? String == nil
            && row["is_archived"] as? Bool != true
            && !["deleted", "revoked", "access_removed", "archived"].contains(row["record_state"] as? String ?? "")
    }

    public static func existing(workspace: String, viewer: String, scopes: [ScopeRecord], channels: [ChannelRecord]) throws -> ChannelRecord? {
        func active(_ raw: Data) -> Bool {
            guard SelfDeckNavigation.available(raw),
                  let row = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return false }
            return row["access_removed"] as? Bool != true && !["unavailable", "removed"].contains(row["record_state"] as? String ?? "")
        }
        let scopeIds = Set(scopes.filter { $0.workspaceId == workspace && $0.kind == "dm" && active($0.raw) }.map(\.id))
        let matches = channels.filter {
            scopeIds.contains($0.scopeId) && active($0.raw) && SelfDeckNavigation.personalBoard([$0], workspace: workspace, viewer: viewer) != nil
        }
        let unique = Dictionary(grouping: matches, by: \.id).compactMap { $0.value.first }
        guard unique.count <= 1 else { throw ManagementError.unexpected("More than one private Note to self channel was found. No channel was selected.") }
        return unique.first
    }
}

extension WorkspaceSync {
    /// Cached navigation first; only missing DM navigation metadata uses the existing scoped scheduler.
    public func existingSelfDeck(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord) async throws -> ChannelRecord {
        try await identity.requireSigner(npub: connection.signerNpub)
        func local() async throws -> ChannelRecord? {
            let scopes = try await store.reader.scopes(workspaceId: workspace.id)
            let channels = try await store.reader.channels(workspaceId: workspace.id)
            return try SelfDeckNavigation.existing(workspace: workspace.id, viewer: connection.signerNpub, scopes: scopes, channels: channels)
        }
        if let channel = try await local() { return channel }
        let sync = self
        try await engine.perform("note-self:deck:\(workspace.id)", priority: .user) {
            let api = sync.api(origin: try TowerOrigin(connection.origin))
            let scopes = try await api.scopes(workspaceId: workspace.id, appNpub: workspace.appNpub)
            try Task.checkCancellation()
            guard scopes.allSatisfy({ $0.workspaceId == workspace.id }) else { throw TowerError.malformed("scope workspace") }
            try await sync.store.writer.upsertScopes(workspaceId: workspace.id, scopes, complete: false)
            for scope in scopes where scope.kind == "dm" && SelfDeckNavigation.available(scope.raw) {
                let channels = try await api.channels(workspaceId: workspace.id, scopeId: scope.id, appNpub: workspace.appNpub)
                try Task.checkCancellation()
                guard channels.allSatisfy({ $0.workspaceId == workspace.id && $0.scopeId == scope.id }) else { throw TowerError.malformed("channel workspace") }
                try await sync.store.writer.upsertChannels(workspaceId: workspace.id, scopeId: scope.id, channels, complete: false)
            }
        }
        try Task.checkCancellation()
        guard let channel = try await local() else { throw ManagementError.unexpected("Your Note to self Deck is unavailable. No replacement was created.") }
        return channel
    }
}
