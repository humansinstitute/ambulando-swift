import Foundation

extension WorkspaceKeyScope {
    public init(origin: TowerOrigin, signerNpub: String, workspaceId: String) {
        self.init(origin: origin.description, signerNpub: signerNpub, workspaceId: workspaceId)
    }
}

extension SyncEncryption {
    /// Mode is immutable. Only an explicit, successful response may authorize plaintext.
    @discardableResult
    public func probe(client: TowerClient, workspaceId: String, appNpub: String?, identity: IdentityService?, signerNpub: String,
                      force: Bool = false) async throws -> State? {
        let scope = WorkspaceKeyScope(origin: client.origin, signerNpub: signerNpub, workspaceId: workspaceId)
        if !force, probed.contains(scope), let cached = state(scope) { return cached }
        probed.remove(scope)
        do {
            let answer = try await refresh(client: client, workspaceId: workspaceId, appNpub: appNpub, identity: identity, signerNpub: signerNpub)
            probed.insert(scope)
            return answer
        } catch is CancellationError { throw CancellationError() }
        catch let error as LocalVaultError { throw error }
        catch { throw SyncEncryptionError.checking }
    }

    public func isProbed(_ scope: WorkspaceKeyScope) -> Bool { probed.contains(scope) }

    public func forceReprobe(_ scope: WorkspaceKeyScope) { probed.remove(scope) }
}

extension OutboxRequest {
    /// Request for an encrypted workspace: id + sealed envelope + signature over the envelope hash + structure only.
    /// File names, labels, artefact context and every other detail travel inside the sealed plaintext.
    static func buildSealed(_ item: OutboxItem, scope: WorkspaceKeyScope, signer: EventSigner, inheritedAgentRecipient: String? = nil,
                            uploads: [String: MessageAttachment] = [:]) async throws -> Data {
        guard UUID(uuidString: item.id) != nil else { throw TowerError.malformed("message id") }
        let wire = item.attachments.compactMap(\.wire)
        guard wire.count == item.attachments.count, item.attachments.allSatisfy(\.complete) else { throw FileTransferError.notAttachable }
        let attachments = StorageMarkdown.merged(wire, body: item.body).map { uploads[$0.storageObjectId] ?? $0 }
        var metadata: [String: Any] = [:]
        if let context = item.artefactContext {
            _ = try ArtefactChatContext.validate(context, for: item.target)
            metadata[ArtefactChatContext.metadataKey] = try JSONSerialization.jsonObject(with: context)
        }
        if !attachments.isEmpty { metadata["attachments"] = attachments.map(\.requestObject) }
        if !item.mentions.isEmpty { metadata["mentions"] = item.mentions.map(\.requestObject) }
        var mentions = item.mentions.map { (type: $0.type.rawValue, npub: $0.npub) }
        // The branched thread's agent is routed from a structural mention (recipients are visible to NStack by design).
        if item.mentions.isEmpty, item.threadId != nil, let inheritedAgentRecipient, !inheritedAgentRecipient.isEmpty {
            mentions.append((type: "agent", npub: inheritedAgentRecipient))
            metadata["agent_direct_recipient_npub"] = inheritedAgentRecipient
        }
        return try await SyncEncryption.shared.sealedMessageRequest(
            workspaceId: item.workspaceId, channelId: item.channelId, messageId: item.id, threadId: item.threadId,
            createThread: item.createThread, clientRequestId: item.id, body: item.body, metadata: metadata, mentions: mentions,
            attachmentObjectIds: attachments.map(\.storageObjectId), scope: scope, signer: signer).request
    }

    /// Epoch a frozen sealed request was made at, nil for plaintext requests.
    static func sealedEpoch(_ request: Data) -> Int? {
        guard let object = (try? JSONSerialization.jsonObject(with: request)) as? [String: Any], let enc = object["enc"] as? [String: Any] else { return nil }
        return (enc["epoch"] as? NSNumber)?.intValue
    }
}

extension TowerAPI {
    /// Encrypted file upload (protocol 4.6): prepare with the fixed neutral body, bind the blob to the returned object id,
    /// upload, complete. File name, type and hash live only in the sealed message. Resumes a prepared object.
    public func storeEncrypted(workspaceId: String, appNpub: String, bytes: Data, scope: WorkspaceKeyScope,
                               prepared existing: PreparedObject?, onPrepared: @Sendable (PreparedObject) async throws -> Void) async throws -> String {
        guard scope.workspaceId == workspaceId.lowercased(), scope.origin == client.origin.description,
              try await client.encryptedScope(workspaceId: workspaceId, appNpub: appNpub) == scope,
              let state = await SyncEncryption.shared.state(scope), !state.rotationRequired, let epoch = state.epoch else {
            throw SyncEncryptionError.checking
        }
        guard await SyncEncryption.shared.keyring.hasKey(epoch: epoch, scope: scope) else {
            await SyncEncryption.shared.forceReprobe(scope)
            throw SyncEncryptionError.keyMissing(epoch: epoch)
        }
        var prepared = existing
        if let current = prepared, try await storageObject(objectId: current.objectId) == nil { prepared = nil }
        if prepared == nil {
            let size = bytes.count + 8 + 4 + SyncCipher.nonceBytes + SyncCipher.tagBytes
            let body = try rawJSON(["file_name": "nstack-sync.bin", "content_type": "application/octet-stream", "size_bytes": size])
            let o = try object(try await client.request(method: "POST", path: Self.base(workspaceId) + "/storage/prepare", appNpub: appNpub, jsonBody: body), "storage prepare")
            guard let id = lowerUUID(o["object_id"] as? String), o["is_public"] as? Bool != true, let upload = o["upload_url"] as? String else {
                throw TowerError.malformed("storage prepare")
            }
            let fresh = PreparedObject(objectId: id, uploadURL: upload)
            try await onPrepared(fresh)
            prepared = fresh
        }
        guard let prepared else { throw FileTransferError.notAttachable }
        let meta = try await storageObject(objectId: prepared.objectId)
        if !(meta?["completed_at"] is String) {
            let blob = try await SyncEncryption.shared.keyring.sealBlob(bytes, objectId: prepared.objectId, scope: scope)
            try await upload(prepared, bytes: blob, contentType: "application/octet-stream")
            try await completeStorage(objectId: prepared.objectId, sizeBytes: blob.count, sha256: SHA256Hex.of(blob))
        }
        guard let done = try await storageObject(objectId: prepared.objectId), done["completed_at"] is String, done["is_public"] as? Bool != true,
              flexibleInt(done["size_bytes"]) == bytes.count + 8 + 4 + SyncCipher.nonceBytes + SyncCipher.tagBytes else { throw FileTransferError.notAttachable }
        return prepared.objectId
    }
}
