import AmbulandoCore
import Foundation

extension AppModel {
    /// Explicit user action only. The source remains visible and retryable if the server cannot adopt it.
    func openLegacyConversation(messageId: String, channelId: String, in workspace: WorkspaceRecord) {
        guard let sync, let connection, selectedWorkspaceId == workspace.id, canRead, isUnlocked else {
            notice = "Unlock this workspace to open the conversation."
            return
        }
        linkRevision &+= 1
        let epoch = wikiContextEpoch, revision = linkRevision
        Task {
            do {
                let thread = try await sync.adoptThread(connection, workspace, messageId: messageId, channelId: channelId)
                guard revision == linkRevision, canRead, epoch == wikiContextEpoch, selectedWorkspaceId == workspace.id, self.connection?.id == connection.id else { return }
                followLink(.thread(workspaceId: workspace.id, channelId: channelId, threadId: thread.id))
            } catch {
                guard revision == linkRevision, canRead, epoch == wikiContextEpoch else { return }
                notice = error.localizedDescription
            }
        }
    }
}

extension AppModel {
    func legacyConversationForDeletion(messageId: String, channelId: String, in workspace: WorkspaceRecord) async throws -> MessageRecord {
        guard let store, let connection, canRead, isUnlocked, selectedWorkspace?.id == workspace.id,
              selectedWorkspace?.appNpub == workspace.appNpub,
              try await store.reader.canAccessConversation(connectionId: connection.id, workspace: workspace, channelId: channelId),
              let source = try await store.reader.message(workspaceId: workspace.id, id: messageId),
              source.channelId == channelId, source.threadId == nil, !source.deleted, source.rowVersion > 0 else {
            throw ManagementError.unexpected("This message is no longer available to delete.")
        }
        return source
    }

    func deleteLegacyConversation(_ reviewed: MessageRecord, in workspace: WorkspaceRecord) async throws {
        guard let store, let connection, let writes, let sync, canRead, isUnlocked, selectedWorkspace?.id == workspace.id,
              selectedWorkspace?.appNpub == workspace.appNpub, reviewed.workspaceId == workspace.id,
              try await store.reader.canAccessConversation(connectionId: connection.id, workspace: workspace, channelId: reviewed.channelId) else {
            throw ManagementError.unexpected("This workspace or channel is no longer available.")
        }
        let epoch = wikiContextEpoch
        let intent = try await store.reader.legacyMessageDeleteIntent(reviewed: reviewed)
        try await sync.identity.requireSigner(npub: connection.signerNpub)
        guard epoch == wikiContextEpoch, self.connection?.id == connection.id else {
            throw ManagementError.unexpected("The selected workspace changed. Nothing was deleted.")
        }
        _ = try await writes.submit(intent, connection: connection, workspace: workspace)
    }
}
