import Foundation

/// Workspace lifecycle for sync encryption: create a fresh encrypted workspace, deliver keys to members and agents, and
/// rotate after a removal. Keys are generated here, wrapped for each recipient with NIP-44 and sent as wraps only; the
/// server never sees a key. Every step is bound to the origin, signer and workspace it started in.
public enum SyncEncryptionAdmin {
    public struct Created: Sendable, Equatable {
        public let workspaceId: String
        public let initialScopeId: String?
        public let initialChannelId: String?
    }

    /// `POST /workspaces/sync-encrypted` (protocol 4.1). Encryption can only be chosen at creation. The server receives
    /// neutral structural names; the key is stored locally (Keychain) before the request so a lost response never loses it.
    public static func createWorkspace(client: TowerClient, appNpub: String?, identity: IdentityService, signerNpub: String,
                                       keyring: WorkspaceKeyring? = nil, workspaceId: String = UUID().uuidString.lowercased()) async throws -> Created {
        try await identity.requireSigner(npub: signerNpub)
        let sync = SyncEncryption.shared
        let ring = keyring ?? sync.keyring
        let scope = WorkspaceKeyScope(origin: client.origin, signerNpub: signerNpub, workspaceId: workspaceId)
        let key: Data
        if await ring.hasKey(epoch: 1, scope: scope) { key = try await ring.key(epoch: 1, scope: scope) } else {
            key = SyncCipher.randomKey()
            try await ring.install(key: key, epoch: 1, scope: scope)
        }
        let wrapped = try await WorkspaceKeyWrap.wrap(key: key, epoch: 1, workspaceId: workspaceId, to: signerNpub, identity: identity, signerNpub: signerNpub)
        let body = try JSONSerialization.data(withJSONObject: [
            "workspace_id": workspaceId, "name": "Workspace", "initial_scope_name": "General", "initial_channel_name": "general",
            "keys": [["npub": signerNpub, "wrapped_key": wrapped]],
        ], options: [.sortedKeys])
        let reply = try await client.exchange(method: "POST", path: "/api/v4/flightdeck-pg/workspaces/sync-encrypted", appNpub: appNpub, jsonBody: body)
        guard (200..<300).contains(reply.status), let object = try JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
              object["workspace_id"] as? String == workspaceId,
              let encryption = object["encryption"] as? [String: Any], encryption["enabled"] as? Bool == true,
              encryption["protocol"] as? String == "nstack-sync-v1", encryption["epoch"] as? Int == 1 else {
            let code = ((try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any])?["code"] as? String
            throw TowerError.http(status: reply.status, code: code, stage: "sync-encrypted workspace")
        }
        try await sync.record(.init(enabled: true, epoch: 1, rotationRequired: false, membersMissingKey: []), scope: scope)
        return Created(workspaceId: workspaceId, initialScopeId: object["initial_scope_id"] as? String, initialChannelId: object["initial_channel_id"] as? String)
    }

    /// Gives every member the server lists as missing a key every retained epoch this device holds (protocol 4.3), so
    /// late members and agents can read history. Returns the npubs served. Wrapping needs an unlocked identity.
    @discardableResult
    public static func deliverKeys(client: TowerClient, workspaceId: String, appNpub: String, identity: IdentityService, signerNpub: String, recipient: String? = nil) async throws -> [String] {
        let sync = SyncEncryption.shared
        let scope = WorkspaceKeyScope(origin: client.origin, signerNpub: signerNpub, workspaceId: workspaceId)
        let state = try await sync.refresh(client: client, workspaceId: workspaceId, appNpub: appNpub, identity: identity, signerNpub: signerNpub)
        guard state.enabled, let current = state.epoch else { return [] }
        let missing = state.membersMissingKey.filter { NostrKeys.isValidNpub($0) && $0 != signerNpub && (recipient == nil || recipient == $0) }
        guard !missing.isEmpty else { return [] }
        guard await sync.keyring.hasKey(epoch: current, scope: scope) else { throw SyncEncryptionError.keyMissing(epoch: current) }
        var served = Set<String>()
        for epoch in 1...current {
            guard await sync.keyring.hasKey(epoch: epoch, scope: scope) else { continue }
            let key = try await sync.keyring.key(epoch: epoch, scope: scope)
            var entries: [[String: String]] = []
            for npub in missing {
                entries.append(["npub": npub, "wrapped_key": try await WorkspaceKeyWrap.wrap(key: key, epoch: epoch, workspaceId: workspaceId, to: npub, identity: identity, signerNpub: signerNpub)])
            }
            let body = try JSONSerialization.data(withJSONObject: ["epoch": epoch, "keys": entries], options: [.sortedKeys])
            let reply = try await client.exchange(method: "POST", path: try TowerAPI.base(workspaceId) + "/sync-encryption/keys", appNpub: appNpub, jsonBody: body)
            guard (200..<300).contains(reply.status) else { throw TowerError.http(status: reply.status, code: nil, stage: "sync-encryption keys") }
            served.formUnion(missing)
        }
        return missing.filter(served.contains)
    }

    /// Publishes epoch `e+1` wrapped for exactly the current member set (people and agents), after a removal made the
    /// workspace `rotation_required` (protocol 4.4). A caller without `workspace.manage` gets 403 and simply waits.
    /// Returns the new epoch, or nil when no rotation was needed or allowed.
    @discardableResult
    public static func rotateIfRequired(client: TowerClient, workspaceId: String, appNpub: String, identity: IdentityService, signerNpub: String,
                                        force: Bool = false) async throws -> Int? {
        let sync = SyncEncryption.shared
        let scope = WorkspaceKeyScope(origin: client.origin, signerNpub: signerNpub, workspaceId: workspaceId)
        let state = try await sync.refresh(client: client, workspaceId: workspaceId, appNpub: appNpub, identity: identity, signerNpub: signerNpub)
        guard state.enabled, let current = state.epoch, state.rotationRequired || force, await sync.keyring.hasKey(epoch: current, scope: scope) else { return nil }
        let members = try await TowerAPI(client: client).members(workspaceId: workspaceId, appNpub: appNpub)
        let npubs = Array(Set(members.map(\.npub) + [signerNpub])).sorted()
        let next = current + 1
        let key = SyncCipher.randomKey()
        var entries: [[String: String]] = []
        for npub in npubs {
            entries.append(["npub": npub, "wrapped_key": try await WorkspaceKeyWrap.wrap(key: key, epoch: next, workspaceId: workspaceId, to: npub, identity: identity, signerNpub: signerNpub)])
        }
        // The atomic rotation includes our self-wrap. A lost response is recoverable from it.
        // Never install an unconfirmed candidate over a competing device's winning epoch.
        let body = try JSONSerialization.data(withJSONObject: ["expected_epoch": current, "epoch": next, "keys": entries], options: [.sortedKeys])
        let reply = try await client.exchange(method: "POST", path: try TowerAPI.base(workspaceId) + "/sync-encryption/rotate", appNpub: appNpub, jsonBody: body)
        switch reply.status {
        case 200..<300:
            try await sync.keyring.install(key: key, epoch: next, scope: scope)
            try await sync.record(.init(enabled: true, epoch: next, rotationRequired: false, membersMissingKey: []), scope: scope)
            await sync.forceReprobe(scope)
            return next
        case 403, 409:
            // Another key holder may have won the compare-and-swap.
            await sync.forceReprobe(scope)
            return nil
        default:
            throw TowerError.http(status: reply.status, code: nil, stage: "sync-encryption rotate")
        }
    }

    /// Membership is already committed. A failed key operation must not prompt a repeat membership mutation.
    static func membershipChanged(client: TowerClient, connection: ConnectionRecord, workspace: WorkspaceRecord,
                                  identity: IdentityService, removed: Bool) async throws {
        do {
            guard let scope = try await client.encryptedScope(workspaceId: workspace.id, appNpub: workspace.appNpub) else { return }
            await SyncEncryption.shared.forceReprobe(scope)
            if removed {
                _ = try await rotateIfRequired(client: client, workspaceId: workspace.id, appNpub: workspace.appNpub,
                                               identity: identity, signerNpub: connection.signerNpub)
                if await SyncEncryption.shared.state(scope)?.rotationRequired == true { throw SyncEncryptionError.checking }
            } else {
                _ = try await deliverKeys(client: client, workspaceId: workspace.id, appNpub: workspace.appNpub,
                                          identity: identity, signerNpub: connection.signerNpub)
            }
        } catch {
            throw ManagementError.unexpected(removed
                ? "Member removed. Key rotation is pending. Sync will retry."
                : "Membership saved. Key delivery is pending. Sync will retry.")
        }
    }

    /// Best-effort upkeep run with each workspace refresh: give new members and agents their keys, and rotate after a
    /// removal if this member may. Failures leave everything waiting (no key, no plaintext); a locked identity does nothing.
    public static func maintain(client: TowerClient, workspaceId: String, appNpub: String, identity: IdentityService, signerNpub: String) async {
        // Probe even while locked (reads need to know); wrapping keys for others needs the unlocked identity.
        guard (try? await client.encryptedScope(workspaceId: workspaceId, appNpub: appNpub)) != nil, case .unlocked = await identity.state else { return }
        _ = try? await deliverKeys(client: client, workspaceId: workspaceId, appNpub: appNpub, identity: identity, signerNpub: signerNpub)
        _ = try? await rotateIfRequired(client: client, workspaceId: workspaceId, appNpub: appNpub, identity: identity, signerNpub: signerNpub)
    }
}
