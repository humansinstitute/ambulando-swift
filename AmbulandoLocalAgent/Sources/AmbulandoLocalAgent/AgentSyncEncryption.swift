import Foundation
import enum AmbulandoSyncCrypto.SyncCipher
import enum AmbulandoSyncCrypto.SyncPayload
import struct AmbulandoSyncCrypto.SyncEnvelope
import struct AmbulandoSyncCrypto.SyncEncryptionContext

extension NStackAgentClient {
    struct KeyReport: Decodable, Sendable {
        struct Wrap: Decodable, Sendable {
            let epoch: Int
            let wrapper_npub: String
            let wrapped_key: String
        }
        let enabled: Bool
        let epoch: Int?
        let rotation_required: Bool?
        let my_keys: [Wrap]?
        let `protocol`: String?
    }

    struct AgentKeys: Sendable {
        let epoch: Int
        let key: Data
        let wraps: [KeyReport.Wrap]
    }

    private func protectionID(_ binding: WorkspaceEnrollmentBinding) -> String {
        "notification-epoch:" + SHA256Hex.of([binding.origin, binding.workspaceId, binding.agentNpub])
    }

    private func legacyProtectionID(_ binding: WorkspaceEnrollmentBinding) -> String? {
        guard !binding.appNpub.isEmpty else { return nil }
        return "notification-epoch:" + SHA256Hex.of([binding.origin, binding.workspaceId, binding.appNpub, binding.agentNpub])
    }

    func requireEncryptedWorkspace(_ binding: WorkspaceEnrollmentBinding) throws {
        let id = protectionID(binding)
        if try database?.getSetting(id) == nil { try database?.setSetting(id, value: "1") }
        protectedEpochs[id] = max(1, protectedEpochs[id] ?? 0)
    }

    // Only the highest observed epoch is durable. Key bytes stay inside this helper.
    func agentKeys(_ binding: WorkspaceEnrollmentBinding) async throws -> AgentKeys? {
        guard binding.agentNpub == identity.npub else { throw LocalAgentError.message("Wrong agent for workspace.") }
        let data = try await executeJSON(binding: binding, method: "GET",
            pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/sync-encryption")
        let report = try JSONDecoder().decode(KeyReport.self, from: data)
        let id = protectionID(binding)
        let saved = try database?.getSetting(id)
        let legacySaved = try legacyProtectionID(binding).flatMap { try database?.getSetting($0) }
        let savedFloor = max(saved.map { Int($0) ?? Int.max } ?? 0, legacySaved.map { Int($0) ?? Int.max } ?? 0)
        let floor = max(protectedEpochs[id] ?? 0, savedFloor)
        if !report.enabled {
            guard floor == 0, report.epoch == nil, report.protocol == nil, report.my_keys?.isEmpty != false else {
                throw LocalAgentError.message("Workspace encryption could not be confirmed.")
            }
            return nil
        }
        try requireEncryptedWorkspace(binding)
        guard report.protocol == "nstack-sync-v1", let epoch = report.epoch, epoch >= max(1, floor) else {
            throw LocalAgentError.message("Invalid workspace encryption epoch.")
        }
        protectedEpochs[id] = epoch
        if saved != String(epoch) { try database?.setSetting(id, value: String(epoch)) }
        guard report.rotation_required == false, let wraps = report.my_keys,
              let wrap = wraps.first(where: { $0.epoch == epoch }) else {
            throw LocalAgentError.message("Workspace key unavailable or rotating. Retry after owner sync.")
        }
        let key = try identity.openWorkspaceKey(wrap.wrapped_key, wrapper: wrap.wrapper_npub, workspace: binding.workspaceId, epoch: epoch)
        return AgentKeys(epoch: epoch, key: key, wraps: wraps)
    }

    func agentContext(_ binding: WorkspaceEnrollmentBinding, _ notice: AgentNotificationEnvelope) async throws -> (NotificationContextPayload, String?) {
        guard let keys = try await agentKeys(binding) else {
            return (try await fetchNotificationContext(binding: binding, notificationId: notice.id), nil)
        }
        guard notice.state == "active", let source = notice.source, isLowercaseUUID(source.id),
              let channel = source.channel_id, isLowercaseUUID(channel), let author = notice.author_npub else {
            throw LocalAgentError.message("Invalid encrypted notification route.")
        }
        // No signed task-instruction contract exists. Never turn an unsigned task into a model prompt.
        guard source.type == "message" else {
            return (.init(notification: notice, thread: nil, channel: nil, trigger: .init(type: "unsupported"), window: nil), nil)
        }
        let base = "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)"
        let raw = try await executeJSON(binding: binding, method: "GET", pathAndQuery: base + "/messages/" + source.id)
        struct Record: Decodable { let message: SignedTriggerMessage }
        var message = try JSONDecoder().decode(Record.self, from: raw).message
        guard message.id == source.id, message.channel_id == channel, message.workspace_id == binding.workspaceId,
              message.created_by_actor_npub == author, message.record_state == "active", message.deleted_at == nil,
              message.body == "[encrypted]", message.thread_id == source.thread_id, message.thread_id != nil,
              source.version == nil || source.version == message.row_version,
              let row = (try JSONSerialization.jsonObject(with: raw) as? [String: Any])?["message"] as? [String: Any],
              let metadata = row["metadata"] as? [String: Any] else {
            throw LocalAgentError.message("Encrypted message did not match its notification.")
        }
        let envelope = try SyncEnvelope(json: metadata["sync_enc"])
        guard envelope.epoch <= keys.epoch, let wrap = keys.wraps.first(where: { $0.epoch == envelope.epoch }) else {
            throw LocalAgentError.message("Missing key for this notification. Retry after workspace sync.")
        }
        let key = envelope.epoch == keys.epoch ? keys.key : try identity.openWorkspaceKey(wrap.wrapped_key,
            wrapper: wrap.wrapper_npub, workspace: binding.workspaceId, epoch: envelope.epoch)
        let plain = try SyncCipher.open(envelope, key: key, context: .message(workspaceId: binding.workspaceId,
            epoch: envelope.epoch, channelId: channel, messageId: source.id))
        let opened = try SyncPayload.parseMessage(plain)
        guard !opened.body.isEmpty, opened.body.utf8.count <= 100_000 else { throw LocalAgentError.message("Invalid encrypted message size.") }
        message.body = envelope.signedBody
        var descriptor: TriggerChannelDescriptor?
        if notice.kind == "direct_message" {
            struct Channel: Decodable { let channel: TriggerChannelDescriptor }
            let data = try await executeJSON(binding: binding, method: "GET", pathAndQuery: base + "/channels/" + channel)
            let fetched = try JSONDecoder().decode(Channel.self, from: data).channel
            guard fetched.id == channel, fetched.workspace_id == binding.workspaceId else { throw LocalAgentError.message("Wrong direct channel.") }
            descriptor = fetched
        }
        return (.init(notification: notice, thread: nil, channel: descriptor, trigger: .init(type: "message", message: message), window: nil), opened.body)
    }

    func sealReply(_ binding: WorkspaceEnrollmentBinding, body: String, parent: String, id: String, type: String) async throws -> SyncEnvelope? {
        guard let keys = try await agentKeys(binding) else { return nil }
        guard isLowercaseUUID(parent), isLowercaseUUID(id) else { throw LocalAgentError.message("Invalid encrypted reply route.") }
        let context = SyncEncryptionContext(workspaceId: binding.workspaceId, epoch: keys.epoch, type: type, context: "\(parent):\(id)")
        let clear = try SyncPayload.message(body: body)
        // The request hash includes ciphertext. Reuse a sealed outbox entry only after authenticating
        // it under the current key and checking the exact payload, including after helper restart.
        let cache = protectionID(binding) + ":reply:" + id
        if let encoded = try database?.getSetting(cache), !encoded.isEmpty {
            let prior = try SyncEnvelope(json: JSONSerialization.jsonObject(with: Data(encoded.utf8)))
            if prior.epoch == keys.epoch {
                guard try SyncCipher.open(prior, key: keys.key, context: context) == clear else {
                    throw LocalAgentError.message("Encrypted delivery changed. Check the pending reply.")
                }
                return prior
            }
        }
        let sealed = try SyncCipher.seal(clear, key: keys.key, context: context)
        try database?.setSetting(cache, value: sealed.canonicalJSON)
        return sealed
    }
}
