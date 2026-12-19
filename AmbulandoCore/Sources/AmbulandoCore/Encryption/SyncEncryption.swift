import Foundation

/// Per-process owner of sync-encryption state and keys. `TowerClient` consults it for every workspace route:
/// writes to an encrypted workspace are gated (fail closed), and message records in responses are decrypted before
/// anything reaches the local database.
/// `refresh` probes it and remembers a positive answer durably, so an encrypted workspace stays gated after relaunch.
public actor SyncEncryption {
    /// The process-wide instance (vault-backed on Mac). Tests replace it with `useForTesting`.
    nonisolated(unsafe) public private(set) static var shared = SyncEncryption(keyring: WorkspaceKeyring(storage: DefaultWorkspaceStorage(service: WorkspaceVaultStorage.keys)))
    public static func useForTesting(_ instance: SyncEncryption) { shared = instance }

    public struct State: Sendable, Equatable {
        public var enabled: Bool
        public var epoch: Int?
        public var rotationRequired: Bool
        public var membersMissingKey: [String]
    }

    public nonisolated let keyring: WorkspaceKeyring
    private var states: [WorkspaceKeyScope: State] = [:]
    var probed = Set<WorkspaceKeyScope>()
    private let flagStorage: WorkspaceKeyStorage

    public init(keyring: WorkspaceKeyring, flagStorage: WorkspaceKeyStorage? = nil) {
        self.keyring = keyring
        self.flagStorage = flagStorage ?? DefaultWorkspaceStorage(service: WorkspaceVaultStorage.flags)
    }

    // MARK: State

    private func flagAccount(_ scope: WorkspaceKeyScope) -> String { scope.prefix + "|sync-encrypted" }

    public func isEncrypted(_ scope: WorkspaceKeyScope) -> Bool {
        if let state = states[scope] { return state.enabled }
        do { return try flagStorage.read(account: flagAccount(scope)) != nil }
        catch {
            #if os(macOS)
            return true // Unknown protection must never select plaintext.
            #else
            return false
            #endif
        }
    }

    public func state(_ scope: WorkspaceKeyScope) -> State? { states[scope] }

    /// Records a probe answer. An enabled workspace never becomes plaintext again (no conversion exists), so a later
    /// "disabled" answer for a workspace known to be encrypted is ignored rather than trusted.
    public func record(_ state: State, scope: WorkspaceKeyScope) async throws {
        if state.enabled {
            if let incoming = state.epoch, let previous = states[scope]?.epoch, incoming < previous {
                throw SyncEncryptionError.staleEpoch(envelope: incoming, current: previous)
            }
            states[scope] = state
            try flagStorage.write(Data("1".utf8), account: flagAccount(scope))
            if let epoch = state.epoch { try await keyring.noteCurrent(epoch: epoch, scope: scope) }
        } else {
            guard states[scope]?.enabled != true, try flagStorage.read(account: flagAccount(scope)) == nil,
                  state.epoch == nil else { throw SyncEncryptionError.checking }
            states[scope] = state
        }
    }

    public func forget(_ scope: WorkspaceKeyScope) async throws {
        probed.remove(scope)
        states[scope] = nil
        try flagStorage.delete(account: flagAccount(scope))
        try await keyring.forget(scope: scope, epochs: Array(1...max(1, (try? await keyring.currentEpoch(scope: scope)) ?? 1)))
    }

    // MARK: Probe and key intake

    /// `GET /workspaces/:id/sync-encryption`, installing every wrapped key addressed to this identity.
    /// Keys whose wrap cannot be opened or verified are skipped (the epoch then simply has no key and work waits).
    @discardableResult
    public func refresh(client: TowerClient, workspaceId: String, appNpub: String?, identity: IdentityService?, signerNpub: String, requireDeliveryReport: Bool = false) async throws -> State {
        let scope = WorkspaceKeyScope(origin: client.origin.description, signerNpub: signerNpub, workspaceId: workspaceId)
        let data: Data
        do {
            data = try await client.request(path: try TowerAPI.base(workspaceId) + "/sync-encryption", appNpub: appNpub)
        } catch TowerError.http(404, _, _) {
            // Old typed servers lack the probe. Require a fresh membership summary with its
            // metadata object. Genesis sets metadata.encryption.protocol, independently of E1.
            guard let appNpub, let signer = client.signer,
                  NostrKeys.npub(publicKeyHex: try await signer.publicKeyHex()) == signerNpub else { throw SyncEncryptionError.checking }
            let matches = try await TowerAPI(client: client).workspaces().filter { $0.id == scope.workspaceId }
            guard matches.count == 1, let match = matches.first, match.appNpub == appNpub, match.role != nil,
                  let row = try JSONSerialization.jsonObject(with: match.raw) as? [String:Any],
                  let metadata = row["metadata"] as? [String:Any],
                  [metadata["encryption"], metadata["encryption_epoch"], row["encryption_epoch"], metadata["sync_enc"]].allSatisfy({ $0 == nil || $0 is NSNull }),
                  NostrKeys.npub(publicKeyHex: try await signer.publicKeyHex()) == signerNpub else { throw SyncEncryptionError.checking }
            let legacy = State(enabled: false, epoch: nil, rotationRequired: false, membersMissingKey: [])
            try await record(legacy, scope: scope)
            return legacy
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw TowerError.malformed("sync encryption state") }
        if let route = object["identity"] as? [String: Any] {
            guard route["workspace_id"] as? String == scope.workspaceId,
                  appNpub == nil || route["app_npub"] as? String == appNpub else { throw SyncEncryptionError.checking }
        }
        struct Mode: Decodable { let enabled: Bool }
        if try !JSONDecoder().decode(Mode.self, from: data).enabled {
            guard object["epoch"] == nil || object["epoch"] is NSNull,
                  object["protocol"] == nil || object["protocol"] is NSNull else { throw SyncEncryptionError.checking }
            let state = State(enabled: false, epoch: nil, rotationRequired: false, membersMissingKey: [])
            try await record(state, scope: scope)
            return state
        }
        guard object["protocol"] as? String == "nstack-sync-v1", let epoch = (object["epoch"] as? NSNumber)?.intValue, epoch >= 1 else {
            throw SyncEncryptionError.unsupported
        }
        #if os(macOS)
        // Pin protection before legacy access or delivery can fail. A nil epoch writes
        // the flag without advancing the marker. Preserve any known epoch for rollback checks.
        if states[scope]?.epoch == nil {
            try await record(State(enabled: true, epoch: nil, rotationRequired: false, membersMissingKey: []), scope: scope)
        }
        #endif
        var needsCurrent = false
        do {
            if let previous = try await keyring.currentEpoch(scope: scope), epoch < previous {
                throw SyncEncryptionError.staleEpoch(envelope: epoch, current: previous)
            }
        } catch is LegacyWorkspaceKeyDenied {
            needsCurrent = true
        }
        var verifiedCurrent = false
        for entry in object["my_keys"] as? [[String: Any]] ?? [] {
            guard let identity, let e = (entry["epoch"] as? NSNumber)?.intValue, e >= 1, e <= epoch, let wrapper = entry["wrapper_npub"] as? String,
                  let wrapped = entry["wrapped_key"] as? String else { continue }
            guard let key = try? await WorkspaceKeyWrap.unwrap(wrapped, epoch: e, workspaceId: workspaceId, wrapperNpub: wrapper, identity: identity, signerNpub: signerNpub) else { continue }
            try await keyring.installVerifiedDelivery(key: key, epoch: e, scope: scope)
            if e == epoch { verifiedCurrent = true }
        }
        if requireDeliveryReport {
            guard object["members_missing_key"] is [String], object["rotation_required"] as? Bool == false else {
                throw SyncEncryptionError.checking
            }
        }
        if needsCurrent {
            guard verifiedCurrent else { throw LegacyWorkspaceKeyDenied() }
            try await keyring.recoverCurrent(epoch: epoch, scope: scope)
        }
        let state = State(enabled: true, epoch: epoch, rotationRequired: object["rotation_required"] as? Bool ?? false,
                          membersMissingKey: object["members_missing_key"] as? [String] ?? [])
        try await record(state, scope: scope)
        return state
    }

    // MARK: Gate (requests)

    /// Workspace id inside a Flight Deck PG path, plus the rest of the path after it.
    static func split(path: String) -> (workspaceId: String, rest: String)? {
        // Typed Flight Deck routes, and App Data (v5) routes of the same workspace: the latter are refused when encrypted.
        for marker in ["/api/v4/flightdeck-pg/workspaces/", "/api/v5/workspaces/"] where path.hasPrefix(marker) {
            let tail = path.dropFirst(marker.count)
            let id = tail.prefix { $0 != "/" }
            guard UUID(uuidString: String(id)) != nil else { return nil }
            return (String(id).lowercased(), (marker.hasPrefix("/api/v5") ? "/v5" : "") + String(tail.dropFirst(id.count)))
        }
        return nil
    }

    func rejectedPlaintext(_ scope: WorkspaceKeyScope) async {
        forceReprobe(scope)
        if states[scope]?.enabled != true {
            try? await record(State(enabled: true, epoch: nil, rotationRequired: false, membersMissingKey: []), scope: scope)
        }
    }

    /// Only the exact structural shapes produced by this client can pass without a content envelope.
    func gate(method: String, path: String, body: Data?, scope: WorkspaceKeyScope) throws {
        guard let parts = Self.split(path: path), method.uppercased() != "GET" else { return }
        let rest = parts.rest
        let object = body.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        if method == "POST", let object {
            if rest == "/members", Set(object.keys) == ["member_npub", "role", "kind"],
               let npub = object["member_npub"] as? String, NostrKeys.isValidNpub(npub),
               object["role"] as? String == "member", ["human", "agent"].contains(object["kind"] as? String) { return }
            if rest.range(of: "^/members/[0-9a-fA-F-]{36}/(removal-preview|remove)$", options: .regularExpression) != nil,
               Set(object.keys).isSubset(of: ["confirmation_token", "confirm_npub"]) { return }
            if rest == "/storage/prepare", Set(object.keys) == ["file_name", "content_type", "size_bytes"],
               object["file_name"] as? String == "nstack-sync.bin", object["content_type"] as? String == "application/octet-stream",
               let size = object["size_bytes"] as? Int, size >= 40 { return }
            if rest == "/resource-view-states/mark-viewed", Set(object.keys) == ["resources"],
               let rows = object["resources"] as? [[String: String]], rows.allSatisfy({ row in
                   Set(row.keys) == ["resource_type", "resource_id"] && UUID(uuidString: row["resource_id"] ?? "") != nil &&
                   ViewStateRecord.ResourceType(rawValue: row["resource_type"] ?? "") != nil
               }) { return }
        }
        if method == "PUT", rest.hasPrefix("/resource-view-states/"), let object,
           Set(object.keys).isSubset(of: ["expected_inbox_version", "dismissed_activity_version", "unread", "viewed_activity_version"]),
           object.values.allSatisfy({ $0 is NSNumber || $0 is NSNull }) { return }
        let isMessagePost = method.uppercased() == "POST" && rest.range(of: "^/channels/[0-9a-fA-F-]{36}/messages$", options: .regularExpression) != nil
        let isMessagePatch = method.uppercased() == "PATCH" && rest.range(of: "^/messages/[0-9a-fA-F-]{36}$", options: .regularExpression) != nil
        if isMessagePost || isMessagePatch {
            let allowed: Set<String> = isMessagePost
                ? ["id", "enc", "message_signature", "thread_id", "create_thread", "mentions", "attachments", "client_request_id"]
                : ["enc", "row_version", "message_signature"]
            guard let object, Set(object.keys).isSubset(of: allowed), let envelope = try? SyncEnvelope(json: object["enc"]) else { throw SyncEncryptionError.unsupported }
            guard let state = states[scope], state.epoch == envelope.epoch, !state.rotationRequired else {
                forceReprobe(scope)
                throw SyncEncryptionError.checking
            }
            return
        }
        if method.uppercased() == "DELETE", body == nil, rest.range(of: "^/messages/[0-9a-fA-F-]{36}$", options: .regularExpression) != nil { return }
        throw SyncEncryptionError.unsupported
    }

    // MARK: Reveal (responses)

    /// Decrypts every message object in a response (`metadata.sync_enc`), replacing the `[encrypted]` placeholder.
    /// A message whose key is missing throws `keyMissing` (the caller waits); a placeholder with no envelope is refused.
    func reveal(_ data: Data, scope: WorkspaceKeyScope) async throws -> Data {
        guard isEncrypted(scope), let root = try? JSONSerialization.jsonObject(with: data) else { return data }
        let revealed = try await revealValue(root, scope: scope)
        return try JSONSerialization.data(withJSONObject: revealed, options: [.sortedKeys])
    }

    func revealValue(_ value: Any, scope: WorkspaceKeyScope) async throws -> Any {
        if let array = value as? [Any] {
            var out: [Any] = []
            for item in array { out.append(try await revealValue(item, scope: scope)) }
            return out
        }
        guard var object = value as? [String: Any] else { return value }
        if let readable = try await openTyped(object, scope: scope) { return readable }
        for (key, child) in object where child is [String: Any] || child is [Any] { object[key] = try await revealValue(child, scope: scope) }
        return object
    }

    // MARK: Message request (seal)

    /// The exact request body for an encrypted chat send or edit: sealed `enc`, a signature over the envelope hash, and
    /// structure only. Never contains body, labels, file names or any metadata. Throws `keyMissing` while there is no
    /// key for the current epoch.
    func sealedMessageRequest(workspaceId: String, channelId: String, messageId: String, threadId: String?, createThread: Bool,
                              clientRequestId: String, body: String, metadata: [String: Any], mentions: [(type: String, npub: String)],
                              attachmentObjectIds: [String], revision: (expectedRowVersion: Int, next: Int)? = nil,
                              scope: WorkspaceKeyScope, signer: EventSigner) async throws -> (request: Data, epoch: Int) {
        let plaintext = try SyncPayload.message(body: body, metadata: metadata)
        let envelope = try await keyring.seal(plaintext, type: "message", context: "\(channelId.lowercased()):\(messageId.lowercased())", scope: scope)
        let signed = try await MessageInstructionSignature.sign(body: envelope.signedBody, workspaceId: workspaceId, channelId: channelId,
                                                                threadId: threadId, messageId: revision == nil ? nil : messageId,
                                                                revision: revision?.next, signer: signer)
        guard signed.signerNpub == scope.signerNpub, workspaceId.lowercased() == scope.workspaceId else { throw IdentityError.signerMismatch }
        var object: [String: Any] = ["id": messageId, "enc": envelope.object, "message_signature": signed.requestObject]
        if let revision {
            object["id"] = nil
            object["row_version"] = revision.expectedRowVersion
        } else {
            object["client_request_id"] = clientRequestId
            if let threadId { object["thread_id"] = threadId } else { object["create_thread"] = createThread }
            if !mentions.isEmpty { object["mentions"] = mentions.map { ["type": $0.type, "npub": $0.npub] } }
            if !attachmentObjectIds.isEmpty { object["attachments"] = attachmentObjectIds.map { ["storage_object_id": $0] } }
        }
        return (try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), envelope.epoch)
    }
}
