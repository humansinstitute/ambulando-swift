import Foundation

public struct AdoptedThread: Sendable {
    public let thread: ThreadRecord
    public let message: MessageRecord
}

extension TowerAPI {
    /// Explicit conversion of a saved, threadless post using the existing thread creation operation.
    /// Both returned records are required: older servers may ignore the adoption fields and create an empty thread.
    public func adoptThread(workspaceId: String, appNpub: String, source: MessageRecord) async throws -> AdoptedThread {
        guard source.workspaceId == workspaceId, source.threadId == nil, !source.deleted, source.rowVersion > 0 else {
            throw ManagementError.invalid("This message cannot start a new conversation.")
        }
        // Older servers ignore unknown POST fields. Require positive support before any mutation.
        let descriptor = try await client.request(path: try Self.base(workspaceId) + "/descriptor", appNpub: appNpub)
        let advertised = ((try? JSONSerialization.jsonObject(with: descriptor)) as? [String: Any])?["capabilities"] as? [String] ?? []
        guard advertised.contains("pg_thread_source_adoption_v1") else {
            throw ManagementError.unexpected("The server cannot convert this message to a conversation yet. Try again after the server update.")
        }
        let firstLine = source.body.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? "Conversation"
        let title = String(firstLine.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(ThreadTitle.maxLength))
        let body: [String: Any] = ["title": title.isEmpty ? "Conversation" : title, "source_message_id": source.id,
            "adopt_source_message": true, "source_row_version": source.rowVersion]
        let response = try await client.exchange(method: "POST",
            path: try Self.base(workspaceId) + "/channels/" + Self.uuid(source.channelId) + "/threads", appNpub: appNpub,
            jsonBody: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
        let object = ((try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]) ?? [:]
        guard (200..<300).contains(response.status) else {
            if object["code"] as? String == "encrypted_source_adoption_unsupported" {
                throw ManagementError.unexpected("This encrypted message cannot be converted to a thread yet. Its content has been kept.")
            }
            if response.status == 409 { throw ManagementError.conflict("This message changed elsewhere. Reopen it and try again.") }
            throw ManagementError.unexpected("Could not open this conversation (HTTP \(response.status)).")
        }
        guard let threadRow = object["thread"] as? [String: Any], let messageRow = object["message"] as? [String: Any] else {
            throw ManagementError.unexpected("The server cannot convert this message to a conversation yet. Try again after the server update.")
        }
        let thread = try ThreadRecord(raw: JSONSerialization.data(withJSONObject: threadRow, options: [.sortedKeys]))
        let message = try MessageRecord(raw: JSONSerialization.data(withJSONObject: messageRow, options: [.sortedKeys]))
        guard thread.workspaceId == workspaceId, thread.channelId == source.channelId, thread.sourceMessageId == source.id,
              !thread.deleted, !thread.archived, message.id == source.id, message.workspaceId == workspaceId, message.channelId == source.channelId,
              message.threadId == thread.id, message.body == source.body, message.rowVersion > source.rowVersion, !message.deleted else {
            throw ManagementError.unexpected("The server did not confirm this message's conversation. Nothing was opened.")
        }
        return AdoptedThread(thread: thread, message: message)
    }
}

extension WorkspaceSync {
    /// Called only by an explicit Open thread action; reading a feed never changes its records.
    public func adoptThread(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, messageId: String, channelId: String) async throws -> ThreadRecord {
        try await identity.requireSigner(npub: connection.signerNpub)
        guard try await store.reader.canAccessConversation(connectionId: connection.id, workspace: workspace, channelId: channelId) else {
            throw ManagementError.unexpected("This workspace or channel is no longer available.")
        }
        let api = api(origin: try TowerOrigin(connection.origin))
        guard let source = try await api.message(workspaceId: workspace.id, appNpub: workspace.appNpub, messageId: messageId),
              source.workspaceId == workspace.id, source.channelId == channelId, source.id == messageId, !source.deleted else {
            throw ManagementError.unexpected("This message is no longer available.")
        }
        if let threadId = source.threadId {
            let thread = try await api.thread(workspaceId: workspace.id, appNpub: workspace.appNpub, threadId: threadId)
            guard thread.workspaceId == workspace.id, thread.channelId == channelId, !thread.deleted, !thread.archived else {
                throw ManagementError.unexpected("This conversation is no longer available.")
            }
            try await identity.requireSigner(npub: connection.signerNpub)
            guard try await store.reader.canAccessConversation(connectionId: connection.id, workspace: workspace, channelId: channelId) else {
                throw ManagementError.unexpected("This workspace or channel is no longer available.")
            }
            _ = try await store.writer.upsertMessages([source])
            _ = try await store.writer.upsertThreads(workspaceId: workspace.id, [thread])
            return thread
        }
        let result = try await api.adoptThread(workspaceId: workspace.id, appNpub: workspace.appNpub, source: source)
        try await identity.requireSigner(npub: connection.signerNpub)
        guard try await store.reader.canAccessConversation(connectionId: connection.id, workspace: workspace, channelId: channelId) else {
            throw ManagementError.unexpected("This workspace or channel is no longer available.")
        }
        _ = try await store.writer.upsertThreads(workspaceId: workspace.id, [result.thread])
        _ = try await store.writer.upsertMessages([result.message])
        return result.thread
    }
}

extension StoreReader {
    /// Refuses a confirmation whose reviewed message changed locally; the server checks this exact revision again.
    public func legacyMessageDeleteIntent(reviewed: MessageRecord) throws -> WriteIntent {
        guard !reviewed.deleted, reviewed.threadId == nil, reviewed.rowVersion > 0,
              let current = try message(workspaceId: reviewed.workspaceId, id: reviewed.id), !current.deleted,
              current.channelId == reviewed.channelId, current.threadId == nil,
              current.rowVersion == reviewed.rowVersion, current.body == reviewed.body else {
            throw ManagementError.conflict("This message changed. Close this review and reopen Delete to review the current message.")
        }
        return WriteIntent(kind: .messageDelete, targetId: reviewed.id,
            payload: ["channel_id": reviewed.channelId, "row_version": reviewed.rowVersion])
    }

    /// Checks current local membership boundaries before and after a command's network requests.
    public func canAccessConversation(connectionId: String, workspace: WorkspaceRecord, channelId: String) throws -> Bool {
        func available(_ raw: Data) -> Bool {
            guard let row = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { return false }
            return !["deleted", "revoked", "access_removed", "archived"].contains(row["record_state"] as? String ?? "active")
                && row["access_removed"] as? Bool != true && row["deleted_at"] as? String == nil
        }
        guard let current = try workspaces(connectionId: connectionId).first(where: { $0.id == workspace.id }),
              current.appNpub == workspace.appNpub, available(current.raw),
              let channel = try channel(workspaceId: workspace.id, id: channelId), available(channel.raw),
              let scope = try scopes(workspaceId: workspace.id).first(where: { $0.id == channel.scopeId }), available(scope.raw) else { return false }
        return true
    }
}
