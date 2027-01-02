import Foundation

// MARK: - NStack Discovery (`/.well-known/nstack.json`)

public struct NStackDiscoveryDocument: Codable, Sendable, Equatable {
    public struct Stack: Codable, Sendable, Equatable {
        public let tower_npub: String
        public let name: String?
    }
    public struct Service: Codable, Sendable, Equatable {
        public let id: String
        public let kind: String
        public let endpoint: String
        public let version: String?
        public let capabilities: [String]?
    }
    public let schema: String
    public let schema_version: Int
    public let stack: Stack
    public let services: [Service]

    public var towerService: Service? {
        services.first(where: { $0.kind == "tower" })
    }

    public func supports(_ capability: String) -> Bool {
        towerService?.capabilities?.contains(capability) == true
    }
}

public struct NStackDiscoveryReport: Sendable, Equatable {
    public let requestedOrigin: String
    public let advertisedEndpoint: String
    public let originMatchesRequested: Bool
    public let towerNpub: String
    public let supportsAgentNotificationsV1: Bool
    public let supportsFlightDeckPG: Bool
    public let supportsWorkspacesCoreV1: Bool
    public let capabilities: [String]
}

// MARK: - Strict `agent_notifications.v1` Wire Types

/// `POST /agent-notifications/subscriptions` answer (201 created, 200 recovered): the subscription is nested, and `gap`
/// is present only when retention removed rows after a recovered consumer's acknowledged position.
public struct AgentNotificationSubscriptionResponse: Codable, Sendable, Equatable {
    public struct Subscription: Codable, Sendable, Equatable {
        public let id: String
        public let consumer_id: String
        public let floor_at: String?
        public let policy_version: Int?
        public let acked_through_seq: Int64?
        public let created_at: String?
    }
    public struct Gap: Codable, Sendable, Equatable {
        public let code: String
        public let from_seq: Int64
        public let through_seq: Int64
        public let recovery_seq: Int64
    }
    public let recipient_npub: String?
    public let created: Bool?
    public let subscription: Subscription
    public let cursor: String
    public let gap: Gap?

    public var subscription_id: String { subscription.id }
}

public struct AgentNotificationEnvelope: Codable, Sendable, Equatable {
    public struct Source: Codable, Sendable, Equatable {
        public let type: String
        public let id: String
        public let version: Int?
        public let channel_id: String?
        public let thread_id: String?
        public let task_id: String?
        public let doc_id: String?
    }
    public let id: String
    public let seq: Int64
    public let kind: String?
    public let reason: String?
    public let state: String
    public let source: Source?
    public let author_npub: String?
    public let occurred_at: String?
    public let origin_notification_id: String?

    public var isRevokedTombstone: Bool { state == "revoked" }
}

public struct AgentNotificationPage: Codable, Sendable, Equatable {
    public var subscription_id: String? = nil
    public let notifications: [AgentNotificationEnvelope]
    public let next_cursor: String
    public let has_more: Bool
}

public enum AgentNotificationStreamEvent: Sendable, Equatable {
    case ready(sessionExpiresAt: String?)
    case page(AgentNotificationPage)
    case sessionExpired
    case terminalError(code: String)
}

public struct InstructionSignatureEnvelope: Codable, Sendable, Equatable {
    public let version: Int
    public let protocolName: String?
    public let signer_npub: String
    public let body_sha256: String
    public let nostr_event: NostrEvent
    public let revision: Int?
    public let message_id: String?

    enum CodingKeys: String, CodingKey {
        case version
        case protocolName = "protocol"
        case signer_npub
        case body_sha256
        case nostr_event
        case revision
        case message_id
    }
}

public struct SignedTriggerMessage: Codable, Sendable, Equatable {
    public struct Mention: Codable, Sendable, Equatable {
        public let type: String
        public let npub: String?
    }
    public struct Metadata: Codable, Sendable, Equatable {
        public let agent_instruction_signature: InstructionSignatureEnvelope?
        public let agent_direct_recipient_npub: String?
    }
    public let id: String
    public let workspace_id: String
    public let channel_id: String
    /// Tower sends null for a message outside any thread. Such a message decodes (so one row cannot poison a context or
    /// its window) but is never admitted: a reply needs a verified thread route.
    public let thread_id: String?
    public let thread_source_message_id: String?
    public var body: String
    public let created_at: String
    public let created_by_actor_npub: String
    public let record_state: String?
    public let deleted_at: String?
    public let row_version: Int?
    public let mentions: [Mention]?
    public let metadata: Metadata?

    public var instructionEventId: String? {
        metadata?.agent_instruction_signature?.nostr_event.id
    }
}

public struct TriggerChannelDescriptor: Codable, Sendable, Equatable {
    public let id: String
    public let workspace_id: String?
    public let kind: String?
    public let participant_npubs: [String]?
    public let scope_id: String?
    public let name: String?

    public struct AgentChat: Codable, Sendable, Equatable {
        public let context_prompt: String?
    }
    public struct Metadata: Codable, Sendable, Equatable {
        public let agent_chat: AgentChat?
        public let basePrompt: String?
        public let contextPrompt: String?
    }
    public let agent_chat: AgentChat?
    public let metadata: Metadata?

    // Match native channel settings. An explicit empty value clears older defaults.
    var contextPrompt: String {
        let value = agent_chat?.context_prompt ?? metadata?.agent_chat?.context_prompt
            ?? metadata?.basePrompt ?? metadata?.contextPrompt ?? ""
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func isVerifiedTwoPartyDM(agentNpub: String, authorNpub: String) -> Bool {
        guard kind == "dm",
              let participants = participant_npubs,
              participants.count == 2,
              Set(participants).count == 2,
              agentNpub != authorNpub else {
            return false
        }
        return Set(participants) == Set([agentNpub, authorNpub])
    }
}

public struct TriggerTaskDescriptor: Codable, Sendable, Equatable {
    public let id: String
    public let workspace_id: String
    public let channel_id: String
    public let title: String
    public let description: String?
    public let state: String
    public let assigned_to_npub: String?
    public let created_by_actor_npub: String?
    public let row_version: Int?

    public var instructionDigest: String {
        SHA256Hex.of([workspace_id, channel_id, id, title, description ?? "", String(row_version ?? 0)])
    }
}

/// `GET /agent-notifications/{id}/context`: `{notification, policy, channel, thread?, trigger: {type, …}, window?}`.
/// Only message and task triggers are hydrated; other trigger types (task comments, documents, invocations) leave both
/// nil and are suppressed as unsupported by the engine.
public struct NotificationContextPayload: Codable, Sendable, Equatable {
    public struct Trigger: Codable, Sendable, Equatable {
        public let type: String
        public let message: SignedTriggerMessage?
        public let task: TriggerTaskDescriptor?

        public init(type: String, message: SignedTriggerMessage? = nil, task: TriggerTaskDescriptor? = nil) {
            self.type = type; self.message = message; self.task = task
        }

        enum CodingKeys: String, CodingKey { case type, message, task }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try c.decode(String.self, forKey: .type)
            message = type == "message" ? try c.decode(SignedTriggerMessage.self, forKey: .message) : nil
            // Only a task trigger can be an assignment. Task comments (and documents, invocations) are not run as work.
            task = type == "task" ? try c.decode(TriggerTaskDescriptor.self, forKey: .task) : nil
        }
    }
    public struct Window: Codable, Sendable, Equatable {
        public let messages: [SignedTriggerMessage]?
        public let truncated: Bool?
    }
    public let notification: AgentNotificationEnvelope?
    public struct ThreadDescriptor: Codable, Sendable, Equatable {
        public let id: String?
        public let title: String?
    }
    public let thread: ThreadDescriptor?
    public let channel: TriggerChannelDescriptor?
    public let trigger: Trigger
    public let window: Window?

    public var notification_id: String? { notification?.id }
    public var kind: String? { notification?.kind }
    public var trigger_message: SignedTriggerMessage? { trigger.message }
    public var trigger_task: TriggerTaskDescriptor? { trigger.task }
    public var transcript: [SignedTriggerMessage]? { window?.messages }
    public var truncated: Bool? { window?.truncated }
}

public enum NotificationAckOutcome: String, Codable, Sendable {
    case handled
    case suppressed
    case sourceGone = "source_gone"
    case failedPermanent = "failed_permanent"
}

// MARK: - Canonical Instruction Verifier

public enum InstructionVerifier {
    public static func parseISO8601(_ string: String) -> Date? {
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = frac.date(from: string) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    public static func verifyChatTrigger(
        message: SignedTriggerMessage,
        channel: TriggerChannelDescriptor?,
        expectedWorkspaceId: String,
        agentNpub: String,
        trustedAuthors: Set<String>,
        allowUnmentionedDirect: Bool
    ) -> Result<String, LocalAgentError> {
        guard isLowercaseUUID(message.id),
              let threadId = message.thread_id, isLowercaseUUID(threadId),
              message.workspace_id == expectedWorkspaceId,
              isLowercaseUUID(message.channel_id),
              (message.record_state ?? "active") == "active",
              message.deleted_at == nil,
              message.created_by_actor_npub != agentNpub else {
            return .failure(.message("Chat trigger failed basic route/state checks."))
        }
        if !trustedAuthors.contains(message.created_by_actor_npub) {
            return .failure(.message("Author \(message.created_by_actor_npub) is not in trusted authors allowlist."))
        }
        let body = message.body
        guard !body.isEmpty, body.utf8.count <= 100_000 else {
            return .failure(.message("Chat trigger body is empty or exceeds size limit."))
        }
        let isTwoPartyDM = allowUnmentionedDirect && (channel?.isVerifiedTwoPartyDM(agentNpub: agentNpub, authorNpub: message.created_by_actor_npub) == true)
        let isAgentDirectRecipient = message.metadata?.agent_direct_recipient_npub == agentNpub
        let isStructuredMention = (message.mentions ?? []).contains(where: { $0.npub == agentNpub && ["agent", "person", "actor"].contains($0.type) })
        guard isTwoPartyDM || isAgentDirectRecipient || isStructuredMention else {
            return .failure(.message("Chat trigger neither mentions this agent nor is a verified 2-party DM."))
        }

        guard let sig = message.metadata?.agent_instruction_signature,
              sig.version == 1,
              sig.signer_npub == message.created_by_actor_npub,
              sig.body_sha256 == SHA256Hex.of(body),
              NostrKeys.npub(publicKeyHex: sig.nostr_event.pubkey) == message.created_by_actor_npub else {
            return .failure(.message("Missing or mismatched agent_instruction_signature."))
        }

        let event = sig.nostr_event
        func singleTag(_ name: String) -> String? {
            let matching = event.tags.filter { $0.first == name }
            return matching.count == 1 && matching[0].count >= 2 ? matching[0][1] : nil
        }

        guard event.kind == 33358,
              event.content == body,
              singleTag("protocol") == "flightdeck_pg_message_instruction",
              singleTag("body_sha256") == sig.body_sha256,
              singleTag("workspace_id") == expectedWorkspaceId,
              singleTag("channel_id") == message.channel_id else {
            return .failure(.message("Instruction event tags do not match trigger route or body."))
        }

        let rootWithoutThreadTag = (message.id == message.thread_id || message.thread_source_message_id == message.id) &&
            !event.tags.contains(where: { $0.first == "thread_id" })
        guard singleTag("thread_id") == message.thread_id || rootWithoutThreadTag else {
            return .failure(.message("Instruction event thread_id tag does not match trigger thread."))
        }
        if let sigMsgId = sig.message_id, sigMsgId != message.id {
            return .failure(.message("Instruction signature message_id mismatch."))
        }
        if let tagMsgId = singleTag("message_id"), tagMsgId != message.id {
            return .failure(.message("Instruction event message_id mismatch."))
        }
        if let rowVersion = message.row_version {
            if let sigRev = sig.revision, sigRev != rowVersion {
                return .failure(.message("Instruction signature revision mismatch."))
            }
            if let tagRev = singleTag("revision"), tagRev != String(rowVersion) {
                return .failure(.message("Instruction event revision mismatch."))
            }
        }
        if let createdDate = parseISO8601(message.created_at) {
            guard abs(Double(event.created_at) - createdDate.timeIntervalSince1970) < 300 else {
                return .failure(.message("Instruction signature timestamp skew exceeds 300s."))
            }
        }
        guard NostrSerialization.verify(event) else {
            return .failure(.message("Instruction Schnorr signature failed cryptographic verification."))
        }
        return .success(event.id)
    }

    /// `authorNpub` is the instructing actor Tower attests for the notification (the task context carries no creator, so
    /// the engine passes the envelope's `author_npub`, i.e. who assigned or mentioned the agent).
    public static func verifyTaskTrigger(
        task: TriggerTaskDescriptor,
        authorNpub: String?,
        expectedWorkspaceId: String,
        agentNpub: String,
        trustedAuthors: Set<String>
    ) -> Result<String, LocalAgentError> {
        guard isLowercaseUUID(task.id),
              task.workspace_id == expectedWorkspaceId,
              isLowercaseUUID(task.channel_id),
              task.assigned_to_npub == agentNpub else {
            return .failure(.message("Task trigger failed workspace/assignment verification."))
        }
        guard let author = authorNpub, author != agentNpub, trustedAuthors.contains(author) else {
            return .failure(.message("Task author is not in trusted authors allowlist."))
        }
        return .success(task.instructionDigest)
    }
}

// MARK: - NStack Agent Client (Strict Exact-Request NIP-98)

final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public actor NStackAgentClient {
    let identity: LocalAgentIdentity
    let database: LocalAgentDatabase?
    var protectedEpochs = [String: Int]()
    let session: URLSession

    public init(identity: LocalAgentIdentity, urlSession: URLSession? = nil, database: LocalAgentDatabase? = nil) {
        self.database = database
        self.identity = identity
        if let urlSession {
            self.session = urlSession
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 30
            cfg.timeoutIntervalForResource = 660
            cfg.httpCookieStorage = nil
            cfg.urlCache = nil
            self.session = URLSession(configuration: cfg, delegate: NoRedirectDelegate(), delegateQueue: nil)
        }
    }

    public func discover(origin: String) async throws -> NStackDiscoveryReport {
        let trimmed = origin.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: trimmed + "/.well-known/nstack.json") else {
            throw LocalAgentError.message("Invalid NStack origin URL.")
        }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw LocalAgentError.httpError(status: status, code: "discovery_failed", body: String(decoding: data.prefix(240), as: UTF8.self))
        }
        let doc = try JSONDecoder().decode(NStackDiscoveryDocument.self, from: data)
        guard let tower = doc.towerService else {
            throw LocalAgentError.message("Discovery document missing tower service.")
        }
        let advertised = tower.endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return NStackDiscoveryReport(
            requestedOrigin: trimmed,
            advertisedEndpoint: advertised,
            originMatchesRequested: advertised.caseInsensitiveCompare(trimmed) == .orderedSame,
            towerNpub: doc.stack.tower_npub,
            supportsAgentNotificationsV1: doc.supports("agent_notifications.v1"),
            supportsFlightDeckPG: doc.supports("flightdeck.pg"),
            supportsWorkspacesCoreV1: doc.supports("workspaces.core.v1"),
            capabilities: tower.capabilities ?? []
        )
    }

    private func policy(for binding: WorkspaceEnrollmentBinding) throws -> AgentSigningPolicy {
        guard let url = URL(string: binding.origin) else { throw LocalAgentError.message("Invalid binding origin.") }
        return AgentSigningPolicy(
            allowedNStackOrigins: [try AgentSigningPolicy.normalizedOrigin(url)],
            allowedWorkspaces: [binding.workspaceId]
        )
    }

    func signedRequest(
        binding: WorkspaceEnrollmentBinding,
        method: String,
        pathAndQuery: String,
        bodyObject: [String: Any]? = nil, routine: Bool = false
    ) throws -> URLRequest {
        let full = binding.origin.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + pathAndQuery
        guard let url = URL(string: full) else { throw LocalAgentError.message("Malformed NStack URL: \(pathAndQuery)") }
        let bodyData = try bodyObject.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]) }
        var req = URLRequest(url: url)
        req.httpMethod = method.uppercased()
        req.httpBody = bodyData
        var signing = try policy(for: binding)
        signing.allowsAgentSourceReads = true
        if routine {
            signing.routineApp = binding.appNpub
            if pathAndQuery.hasPrefix("/api/v5/") {
                req.setValue("6", forHTTPHeaderField: "x-nstack-app-data-manifest-version")
            }
        }
        req.setValue(try identity.nstackAuthorization(url: url, method: method, body: bodyData, policy: signing, includeNonce: true), forHTTPHeaderField: "Authorization")
        if !binding.appNpub.isEmpty {
            req.setValue(binding.appNpub, forHTTPHeaderField: "x-flightdeck-pg-app-npub")
        }
        if bodyData != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    func executeJSON(
        binding: WorkspaceEnrollmentBinding,
        method: String,
        pathAndQuery: String,
        bodyObject: [String: Any]? = nil
    ) async throws -> Data {
        let req = try signedRequest(binding: binding, method: method, pathAndQuery: pathAndQuery, bodyObject: bodyObject)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw LocalAgentError.message("Invalid HTTP response from NStack.")
        }
        guard (200...299).contains(http.statusCode) else {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let code = (obj?["code"] as? String) ?? (obj?["error"] as? String)
            let msg = (obj?["message"] as? String) ?? String(decoding: data.prefix(300), as: UTF8.self)
            if http.statusCode == 409, code == "cursor_gap" {
                throw LocalAgentError.cursorGap(recoveryCursor: obj?["recovery_cursor"] as? String, message: msg)
            }
            if http.statusCode == 410, code == "source_gone" {
                throw LocalAgentError.sourceGone(message: msg)
            }
            if http.statusCode == 403, ["access_revoked", "relationship_removed", "workspace_membership_required"].contains(code ?? "") {
                throw LocalAgentError.accessRevoked(code: code ?? "forbidden", message: msg)
            }
            throw LocalAgentError.httpError(status: http.statusCode, code: code, body: msg)
        }
        return data
    }

    /// Signed activity write that returns any status with its JSON body (409 answers carry the canonical snapshot).
    func executeActivity(binding: WorkspaceEnrollmentBinding, method: String, path: String, body: [String: Any]) async throws -> TowerActivityResponse {
        let req = try signedRequest(binding: binding, method: method, pathAndQuery: path, bodyObject: body)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw LocalAgentError.message("Invalid HTTP response from NStack.") }
        let json = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
        return TowerActivityResponse(status: http.statusCode, json: json)
    }

    public func verifyMembership(binding: WorkspaceEnrollmentBinding) async throws -> String {
        let data = try await executeJSON(
            binding: binding,
            method: "GET",
            pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/me"
        )
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let npub = (json["actor"] as? [String: Any])?["npub"] as? String,
              npub == identity.npub else {
            throw LocalAgentError.message("NStack /me identity mismatch for agent \(identity.npub).")
        }
        return npub
    }

    public func createOrRecoverSubscription(binding: WorkspaceEnrollmentBinding) async throws -> AgentNotificationSubscriptionResponse {
        let data = try await executeJSON(
            binding: binding,
            method: "POST",
            pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/agent-notifications/subscriptions",
            bodyObject: ["consumer_id": binding.consumerId]
        )
        return try JSONDecoder().decode(AgentNotificationSubscriptionResponse.self, from: data)
    }

    public func revokeSubscription(binding: WorkspaceEnrollmentBinding, subscriptionId: String) async throws {
        guard isLowercaseUUID(subscriptionId) else { throw LocalAgentError.message("Invalid subscription ID.") }
        _ = try await executeJSON(
            binding: binding,
            method: "DELETE",
            pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/agent-notifications/subscriptions/\(subscriptionId)"
        )
    }

    public func setNotificationOnlyAccessProfile(binding: WorkspaceEnrollmentBinding) async throws {
        struct Profile: Decodable { let actor_npub: String; let profile: String? }
        let path = "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/agent-notifications/access-profile"
        let current = try await executeJSON(binding: binding, method: "GET", pathAndQuery: path)
        let profile = try JSONDecoder().decode(Profile.self, from: current)
        guard profile.actor_npub == identity.npub else { throw LocalAgentError.message("Wrong access profile identity.") }
        if profile.profile == "notification_only" { return }
        let data = try await executeJSON(binding: binding, method: "PUT", pathAndQuery: path,
                                         bodyObject: ["profile": "notification_only", "scope": "workspace"])
        let saved = try JSONDecoder().decode(Profile.self, from: data)
        guard saved.actor_npub == identity.npub, saved.profile == "notification_only" else {
            throw LocalAgentError.message("NStack did not confirm the notification profile.")
        }
    }

    public func pollNotifications(binding: WorkspaceEnrollmentBinding, cursor: String, limit: Int = 100) async throws -> AgentNotificationPage {
        var comps = URLComponents()
        comps.queryItems = [
            URLQueryItem(name: "cursor", value: cursor),
            URLQueryItem(name: "limit", value: String(min(100, max(1, limit)))),
        ]
        let query = comps.percentEncodedQuery ?? ""
        let data = try await executeJSON(
            binding: binding,
            method: "GET",
            pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/agent-notifications?\(query)"
        )
        return try JSONDecoder().decode(AgentNotificationPage.self, from: data)
    }

    public func streamNotifications(binding: WorkspaceEnrollmentBinding, cursor: String) async throws -> AsyncThrowingStream<AgentNotificationStreamEvent, Error> {
        var comps = URLComponents()
        comps.queryItems = [URLQueryItem(name: "cursor", value: cursor)]
        let query = comps.percentEncodedQuery ?? ""
        let req = try signedRequest(
            binding: binding,
            method: "GET",
            pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/agent-notifications/stream?\(query)"
        )
        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw LocalAgentError.message("Invalid SSE response.")
        }
        guard http.statusCode == 200 else {
            var errData = Data()
            for try await b in bytes { errData.append(b); if errData.count > 4096 { break } }
            let obj = (try? JSONSerialization.jsonObject(with: errData)) as? [String: Any]
            let code = (obj?["code"] as? String) ?? (obj?["error"] as? String)
            let msg = (obj?["message"] as? String) ?? String(decoding: errData, as: UTF8.self)
            if http.statusCode == 409, code == "cursor_gap" {
                throw LocalAgentError.cursorGap(recoveryCursor: obj?["recovery_cursor"] as? String, message: msg)
            }
            throw LocalAgentError.httpError(status: http.statusCode, code: code, body: msg)
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                var eventName = ""
                var dataLines: [String] = []
                do {
                    for try await line in bytes.lines {
                        if line.hasPrefix(":") { continue }
                        if line.isEmpty {
                            let payload = dataLines.joined(separator: "\n")
                            if !eventName.isEmpty, let payloadData = payload.data(using: .utf8) {
                                switch eventName {
                                case "ready":
                                    let obj = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any]
                                    continuation.yield(.ready(sessionExpiresAt: obj?["session_expires_at"] as? String))
                                case "page":
                                    if let page = try? JSONDecoder().decode(AgentNotificationPage.self, from: payloadData) {
                                        continuation.yield(.page(page))
                                    }
                                case "session_expired":
                                    continuation.yield(.sessionExpired)
                                    continuation.finish()
                                    return
                                case "error":
                                    let obj = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any]
                                    let code = obj?["code"] as? String ?? "stream_error"
                                    continuation.yield(.terminalError(code: code))
                                    continuation.finish()
                                    return
                                default:
                                    break
                                }
                            }
                            eventName = ""
                            dataLines = []
                            continue
                        }
                        if line.hasPrefix("event:") {
                            eventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                        } else if line.hasPrefix("data:") {
                            dataLines.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces))
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func fetchNotificationContext(binding: WorkspaceEnrollmentBinding, notificationId: String) async throws -> NotificationContextPayload {
        guard isLowercaseUUID(notificationId) else { throw LocalAgentError.message("Invalid notification ID.") }
        let data = try await executeJSON(
            binding: binding,
            method: "GET",
            pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/agent-notifications/\(notificationId)/context"
        )
        return try JSONDecoder().decode(NotificationContextPayload.self, from: data)
    }

    public func acknowledgeNotification(
        binding: WorkspaceEnrollmentBinding,
        notificationId: String,
        subscriptionId: String,
        outcome: NotificationAckOutcome,
        code: String? = nil
    ) async throws {
        guard isLowercaseUUID(notificationId), isLowercaseUUID(subscriptionId) else {
            throw LocalAgentError.message("Invalid notification or subscription ID.")
        }
        var body: [String: Any] = ["subscription_id": subscriptionId, "outcome": outcome.rawValue]
        if let code { body["code"] = code }
        _ = try await executeJSON(
            binding: binding,
            method: "POST",
            pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/agent-notifications/\(notificationId)/ack",
            bodyObject: body
        )
    }

    public func sendChatReply(
        binding: WorkspaceEnrollmentBinding,
        channelId: String,
        threadId: String,
        body: String,
        deliveryId: String,
        jobId: String,
        originNotificationId: String?
    ) async throws {
        _ = try await sendAgentMessage(binding: binding, channelId: channelId, threadId: threadId,
            body: body, deliveryId: deliveryId, jobId: jobId, originNotificationId: originNotificationId)
    }

    /// Idempotently resolves or creates a 1:1 DM channel between this agent and `participantNpub` in `scopeId`.
    func ensureDirectMessageChannel(
        binding: WorkspaceEnrollmentBinding,
        scopeId: String,
        participantNpub: String,
        current: @Sendable () throws -> Bool = { true }
    ) async throws -> String {
        guard try current(), isLowercaseUUID(scopeId), NostrKeys.isValidNpub(participantNpub) else {
            throw RoutineError.unsupportedAuthority
        }
        let body: [String: Any] = [
            "name": "Direct Message",
            "kind": "dm",
            "participant_npubs": [identity.npub, participantNpub],
        ]
        let data = try await executeJSON(
            binding: binding,
            method: "POST",
            pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/scopes/\(scopeId)/channels",
            bodyObject: body
        )
        guard let response = try JSONSerialization.jsonObject(with: data) as? RoutineObject,
              let channel = response["channel"] as? RoutineObject,
              let id = channel["id"] as? String, isLowercaseUUID(id) else {
            throw RoutineError.writeUnconfirmed
        }
        return id
    }

    /// New local runs create an ordinary channel thread or reply into a signed `reply_to` thread
    /// with optional structured mentions (including `mentions_sha256` on kind `33358`).
    func sendAgentMessage(binding: WorkspaceEnrollmentBinding, channelId: String, threadId: String?,
                          body: String, deliveryId: String, jobId: String,
                          originNotificationId: String? = nil,
                          mentions: [[String: String]] = [],
                          persist: @Sendable (Data) throws -> Void = { _ in },
                          current: @Sendable () throws -> Bool = { true }) async throws -> Data {
        guard try current() else { throw RoutineError.unsupportedAuthority }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let sealed = try await sealReply(binding, body: trimmed, parent: channelId, id: deliveryId, type: "message")
        let signature = try identity.chatInstructionSignature(
            body: sealed?.signedBody ?? trimmed,
            workspaceId: binding.workspaceId,
            channelId: channelId,
            threadId: threadId,
            mentions: mentions
        )
        var metadata: [String: Any] = [
            "ambulando_local_agent_delivery_id": deliveryId,
            "ambulando_local_agent_job_id": jobId,
        ]
        if let originNotificationId, isLowercaseUUID(originNotificationId) {
            metadata["origin_notification_id"] = originNotificationId
        }
        var payload: [String: Any] = [
            "body": trimmed,
            "client_request_id": deliveryId,
            "message_signature": signature,
            "metadata": metadata,
        ]
        if !mentions.isEmpty {
            payload["mentions"] = mentions
        }
        if let sealed {
            payload = ["id": deliveryId, "enc": sealed.object,
                       "client_request_id": deliveryId, "message_signature": signature]
            payload["origin_notification_id"] = metadata["origin_notification_id"]
        }
        if let threadId { payload["thread_id"] = threadId }
        else { payload["create_thread"] = true }
        let bytes = try JSONSerialization.data(withJSONObject: payload)
        try persist(bytes)
        return try await submitAgentMessage(binding: binding, channelId: channelId, bytes: bytes, current: current)
    }

    func submitAgentMessage(binding: WorkspaceEnrollmentBinding, channelId: String, bytes: Data,
                            current: @Sendable () throws -> Bool) async throws -> Data {
        guard let payload = try JSONSerialization.jsonObject(with: bytes) as? RoutineObject
        else { throw RoutineError.invalidResult }
        guard try current() else { throw RoutineError.unsupportedAuthority }
        do {
            return try await executeJSON(
                binding: binding,
                method: "POST",
                pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/channels/\(channelId)/messages",
                bodyObject: payload
            )
        } catch LocalAgentError.httpError(413, let code, _) {
            throw LocalAgentError.httpError(status: 413, code: code,
                body: "The server rejected this reply as too large. Share the complete answer as a text attachment.")
        }
    }

    /// Reads thread messages to reconcile an uncertain chat reply before retrying.
    public func threadContainsDelivery(
        binding: WorkspaceEnrollmentBinding,
        channelId: String,
        threadId: String,
        deliveryId: String,
        expectedBody: String
    ) async throws -> Bool {
        var comps = URLComponents()
        comps.queryItems = [
            URLQueryItem(name: "thread_id", value: threadId),
            URLQueryItem(name: "effective_transcript", value: "true"),
            URLQueryItem(name: "limit", value: "100"),
        ]
        let query = comps.percentEncodedQuery ?? ""
        let data = try await executeJSON(
            binding: binding,
            method: "GET",
            pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/channels/\(channelId)/messages?\(query)"
        )
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let messages = obj["messages"] as? [[String: Any]] else {
            return false
        }
        return messages.contains { row in
            guard row["created_by_actor_npub"] as? String == identity.npub,
                  row["thread_id"] as? String == threadId else { return false }
            if row["client_request_id"] as? String == deliveryId { return true }
            if (row["metadata"] as? [String: Any])?["ambulando_local_agent_delivery_id"] as? String == deliveryId { return true }
            return (row["body"] as? String) == expectedBody
        }
    }

    public func sendTaskComment(
        binding: WorkspaceEnrollmentBinding,
        taskId: String,
        body: String,
        deliveryId: String,
        jobId: String,
        originNotificationId: String?
    ) async throws {
        var metadata: [String: Any] = [
            "client_record_id": deliveryId,
            "ambulando_local_agent_delivery_id": deliveryId,
            "ambulando_local_agent_job_id": jobId,
        ]
        if let originNotificationId, isLowercaseUUID(originNotificationId) {
            metadata["origin_notification_id"] = originNotificationId
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        var payload: [String: Any] = ["body": trimmed, "metadata": metadata]
        if let sealed = try await sealReply(binding, body: trimmed, parent: taskId, id: deliveryId, type: "comment") {
            payload = ["id": deliveryId, "enc": sealed.object]
            payload["origin_notification_id"] = metadata["origin_notification_id"]
        }
        _ = try await executeJSON(
            binding: binding,
            method: "POST",
            pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/tasks/\(taskId)/comments",
            bodyObject: payload
        )
    }

    public func taskCommentsContainDelivery(
        binding: WorkspaceEnrollmentBinding,
        taskId: String,
        deliveryId: String
    ) async throws -> Bool {
        let data = try await executeJSON(
            binding: binding,
            method: "GET",
            pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/tasks/\(taskId)/comments?limit=100"
        )
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let comments = obj["comments"] as? [[String: Any]] else {
            return false
        }
        return comments.contains { row in
            guard row["created_by_actor_npub"] as? String == identity.npub else { return false }
            let meta = row["metadata"] as? [String: Any]
            return row["id"] as? String == deliveryId || meta?["client_record_id"] as? String == deliveryId ||
                   meta?["ambulando_local_agent_delivery_id"] as? String == deliveryId
        }
    }

    /// Best-effort display label lookup for a workspace member npub (used for human-readable @mentions).
    public func memberDisplayName(binding: WorkspaceEnrollmentBinding, npub: String) async -> String? {
        guard NostrKeys.isValidNpub(npub),
              let data = try? await executeJSON(
                  binding: binding,
                  method: "GET",
                  pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/members"
              ),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let members = obj["members"] as? [[String: Any]] else {
            return nil
        }
        for row in members {
            let actor = (row["actor"] as? [String: Any]) ?? row
            guard actor["npub"] as? String == npub else { continue }
            let raw = (actor["display_name"] as? String)
                ?? (actor["label"] as? String)
                ?? (actor["name"] as? String)
                ?? ""
            let cleaned = raw
                .replacingOccurrences(of: "[", with: "")
                .replacingOccurrences(of: "]", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                return String(cleaned.prefix(64))
            }
        }
        return nil
    }
}

extension NStackAgentClient {
    private func routineRequest(_ binding: WorkspaceEnrollmentBinding, path: String,
                                current: @Sendable () throws -> Bool, body: RoutineObject? = nil) async throws -> RoutineObject {
        try Task.checkCancellation()
        guard try current() else { throw RoutineError.unsupportedAuthority }
        let request = try signedRequest(binding: binding, method: body == nil ? "GET" : "POST",
                                        pathAndQuery: path, bodyObject: body, routine: true)
        let (bytes, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, response.url == request.url,
              (200...299).contains(http.statusCode),
              let object = try JSONSerialization.jsonObject(with: bytes) as? RoutineObject else {
            throw RoutineError.writeUnconfirmed
        }
        return object
    }

    func authorRoutine(_ tool: RoutineTool, data: Data, binding: WorkspaceEnrollmentBinding,
                       channel: String, defaults: AgentCapacity = AgentCapacity(), current: @Sendable () throws -> Bool) async throws -> String {
        guard binding.enabled, binding.agentNpub == identity.npub,
              isLowercaseUUID(binding.workspaceId), NostrKeys.isValidNpub(binding.appNpub),
              let origin = URL(string: binding.origin), origin.scheme == "https",
              try AgentSigningPolicy.normalizedOrigin(origin) == binding.origin else {
            throw RoutineError.unsupportedAuthority
        }
        var draft = try RoutineDraft.decode(data)
        if draft.schedule?.missed == nil { draft.schedule?.missed = defaults.missed }
        if draft.schedule?.runs == nil { draft.schedule?.runs = defaults.runs }
        let plan = try RoutinePlan(draft, channel: channel, agent: identity.npub, proposed: tool == .propose)
        let ops = try plan.operations()
        if tool == .validate {
            return try routineJSON(["valid": true, "order": plan.order.map(\.key), "permissions": plan.permissions])
        }

        let base = "/api/v5/workspaces/\(binding.workspaceId)/apps/\(binding.appNpub)"
        let protection = try await routineRequest(binding, path: "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/encryption/state", current: current)
        guard protection["workspace_id"] as? String == binding.workspaceId,
              protection["mode"] as? String == "standard" else { throw RoutineError.unsupportedAuthority }
        try RoutineTool.verifyProfile(try await routineRequest(binding, path: base + "/capabilities", current: current))
        if let prior = draft.base {
            let result = try await routineRequest(binding, path: base + "/tables/routine_versions/rows/" + prior.version, current: current)
            guard let row = result["row"] as? RoutineObject, row["workspace_id"] as? String == binding.workspaceId,
                  row["container_id"] as? String == channel, row["deleted_at"] is NSNull,
                  row["id"] as? String == prior.version, row["routine_id"] as? String == prior.routine,
                  row["version_no"] as? Int == prior.number,
                  ["draft","proposed"].contains(row["state"] as? String ?? "") else { throw RoutineError.staleVersion }
        }
        let response = try await routineRequest(binding, path: base + "/batch", current: current,
                                                body: ["client_mutation_id": plan.version, "ops": ops])
        guard response["status"] as? String == "committed",
              response["client_mutation_id"] as? String == plan.version,
              let results = response["results"] as? [RoutineObject], results.count == ops.count else {
            throw RoutineError.writeUnconfirmed
        }
        for (result, op) in zip(results, ops) {
            guard let row = result["row"] as? RoutineObject, row["workspace_id"] as? String == binding.workspaceId,
                  row["container_id"] as? String == channel, row["id"] as? String == op["key"] as? String,
                  result["table"] as? String == op["table"] as? String,
                  let fields = op["data"] as? RoutineObject,
                  try routineJSON(row.filter { fields.keys.contains($0.key) }) == routineJSON(fields)
            else { throw RoutineError.writeUnconfirmed }
        }
        return try routineJSON(["base":["routine":plan.routine,"version":plan.version,"number":plan.number] as RoutineObject,
                                "state":plan.proposed ? "proposed" : "draft", "payload_sha256":try plan.digest()])
    }
}

extension NStackAgentClient {
    func discoverDevice(_ device: RoutineMachine, scope: RoutineAuthority,
                        current: @Sendable () throws -> Bool) async throws {
        _ = try device.request(.discover, scope: scope)
        guard try current() else { throw RoutineError.unsupportedAuthority }
        let discovery = try await discover(origin: scope.origin)
        guard discovery.originMatchesRequested, discovery.towerNpub == scope.service, try current()
        else { throw RoutineError.unsupportedAuthority }
        let data = try await deviceSend(device, .discover, scope: scope, current: current)
        guard let object = try JSONSerialization.jsonObject(with: data) as? RoutineObject,
              let channels = object["channel_ids"] as? [String], channels.contains(scope.channel)
        else { throw RoutineError.unsupportedAuthority }
    }

    func deviceExchange(_ request: URLRequest, current: @Sendable () throws -> Bool) async throws -> Data {
        try await deviceResponse(request, current: current).get()
    }

    private struct DeviceDenied: Error {}

    private func deviceResponse(_ request: URLRequest, limit: Int = 1048576, failure: RoutineError = .writeUnconfirmed,
                                current: @Sendable () throws -> Bool) async throws -> Result<Data, Error> {
        try Task.checkCancellation()
        guard try current() else { throw RoutineError.unsupportedAuthority }
        let (stream, response) = try await session.bytes(for: request, delegate: NoRedirectDelegate())
        let status = (response as? HTTPURLResponse)?.statusCode
        guard response.url == request.url, status == 200, response.expectedContentLength <= limit else {
            return .failure(status == 404 && response.url == request.url ? DeviceDenied() : failure)
        }
        var data = Data()
        for try await byte in stream {
            guard data.count < limit else { throw RoutineError.invalidResult }
            data.append(byte)
        }
        guard try current() else { throw RoutineError.unsupportedAuthority }
        return .success(data)
    }

    /// Sends one device request naming the reviewed manifest that last worked for this workspace, and only after Tower's
    /// neutral 404 the other reviewed manifest (see `DeviceManifest`). Every other failure is final.
    func deviceSend(_ key: String, preferring hint: String? = nil, limit: Int = 1048576, failure: RoutineError = .writeUnconfirmed,
                    current: @Sendable () throws -> Bool, build: (String) throws -> URLRequest) async throws -> Data {
        for manifest in DeviceManifest.order(key, preferring: hint) {
            switch try await deviceResponse(try build(manifest), limit: limit, failure: failure, current: current) {
            case .success(let data):
                DeviceManifest.remember(key, manifest)
                return data
            case .failure(let error) where error is DeviceDenied: continue
            case .failure(let error): throw error
            }
        }
        throw failure
    }

    func deviceSend(_ device: RoutineMachine, _ operation: RoutineMachine.Operation, scope: RoutineAuthority,
                    limit: Int = 1048576, failure: RoutineError = .writeUnconfirmed,
                    current: @Sendable () throws -> Bool) async throws -> Data {
        try await deviceSend(DeviceManifest.key(origin: scope.origin, workspace: scope.workspace, app: scope.app),
                             limit: limit, failure: failure, current: current) {
            try device.request(operation, scope: scope, manifest: $0)
        }
    }

    func ledger(_ scope: RoutineAuthority, executorID: String, binding: WorkspaceEnrollmentBinding,
                device: RoutineMachine? = nil,
                current: @escaping @Sendable () throws -> Bool,
                authorize: @escaping @Sendable (RoutineConsent, RoutineAuthority.Head, Data?) throws -> RoutineAuthorization
    ) -> RoutineLedger {
        RoutineLedger(scope: scope, executorID: executorID, query: { action in
            if scope.workspaceDevice == true {
                guard let device else { throw RoutineError.unsupportedAuthority }
                return try await self.deviceSend(device, .query(action), scope: scope, current: current)
            }
            return try await self.ledgerExchange(scope, binding: binding, current: current, action: action)
        }, transition: { consent, head, inline in
            guard consent.scope == scope, try current() else { throw RoutineError.unsupportedAuthority }
            let auth = try authorize(consent, head, inline)
            if scope.workspaceDevice == true {
                guard let device else { throw RoutineError.unsupportedAuthority }
                return try await self.deviceSend(device, .transition(auth), scope: scope, current: current)
            }
            return try await self.ledgerExchange(scope, binding: binding, current: current, authorization: auth)
        })
    }

    private func ledgerExchange(_ scope: RoutineAuthority, binding: WorkspaceEnrollmentBinding,
        current: @Sendable () throws -> Bool, action: LedgerQuery? = nil,
        authorization: RoutineAuthorization? = nil) async throws -> Data {
        try Task.checkCancellation()
        guard try current(), binding.enabled, scope.executor == identity.npub, binding.agentNpub == identity.npub,
              scope.origin == binding.origin, scope.workspace == binding.workspaceId, scope.app == binding.appNpub
        else { throw RoutineError.unsupportedAuthority }
        let base = "/api/v5/workspaces/\(scope.workspace)/apps/\(scope.app)"
        let state = try await routineRequest(binding,
            path: "/api/v4/flightdeck-pg/workspaces/\(scope.workspace)/encryption/state", current: current)
        guard state["workspace_id"] as? String == scope.workspace, state["mode"] as? String == "standard"
        else { throw RoutineError.unsupportedAuthority }
        try RoutineTool.verifyProfile(await routineRequest(binding, path: base + "/capabilities", current: current))
        var request: URLRequest
        if let action {
            request = try identity.ledgerRequest(action, scope: scope, binding: binding)
        } else if let authorization, authorization.url == (try LedgerQuery.inspect.request(scope)).0 {
            request = URLRequest(url: authorization.url)
            request.httpMethod = "POST"
            request.httpBody = authorization.body
            request.setValue(authorization.authorization, forHTTPHeaderField: "Authorization")
        } else { throw RoutineError.unsupportedAuthority }
        request.setValue("6", forHTTPHeaderField: "x-nstack-app-data-manifest-version")
        request.setValue(scope.app, forHTTPHeaderField: "x-flightdeck-pg-app-npub")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        try Task.checkCancellation()
        guard try current() else { throw RoutineError.unsupportedAuthority }
        let (data, response) = try await session.data(for: request, delegate: NoRedirectDelegate())
        guard try current(), response.url == request.url, (response as? HTTPURLResponse)?.statusCode == 200,
              data.count <= 1048576 else { throw RoutineError.writeUnconfirmed }
        return data
    }
}

extension NStackAgentClient {
    func routineActor(_ binding: WorkspaceEnrollmentBinding, scope: RoutineAuthority) async throws -> String {
        let discovery = try await discover(origin: binding.origin)
        guard discovery.originMatchesRequested, discovery.towerNpub == scope.service,
              binding.agentNpub == scope.executor, identity.npub == scope.executor,
              binding.workspaceId == scope.workspace, binding.appNpub == scope.app,
              binding.origin == scope.origin, binding.enabled else { throw RoutineError.unsupportedAuthority }
        let data = try await executeJSON(binding: binding, method: "GET",
            pathAndQuery: "/api/v4/flightdeck-pg/workspaces/\(scope.workspace)/me")
        guard let response = try JSONSerialization.jsonObject(with: data) as? RoutineObject,
              let actor = response["actor"] as? RoutineObject, actor["npub"] as? String == scope.executor,
              let id = (actor["actor_id"] ?? actor["id"]) as? String, isLowercaseUUID(id)
        else { throw RoutineError.unsupportedAuthority }
        return id
    }
}

extension NStackAgentClient {
    func routineAsset(_ action: RoutineAction, scope: RoutineAuthority, binding: WorkspaceEnrollmentBinding,
                      device: RoutineMachine? = nil,
                      current: @Sendable () throws -> Bool) async throws -> Data {
        guard try current() else { throw RoutineError.unsupportedAuthority }
        let request: URLRequest
        if scope.workspaceDevice == true {
            guard let device else { throw RoutineError.unsupportedAuthority }
            return try await deviceSend(device, .input(action), scope: scope, limit: 131072, failure: .invalidResult, current: current)
        } else {
            request = try identity.assetRequest(action, scope: scope, binding: binding)
        }
        let (stream, response) = try await session.bytes(for: request, delegate: NoRedirectDelegate())
        guard response.url == request.url, (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= 131072 else { throw RoutineError.invalidResult }
        var data = Data()
        for try await byte in stream {
            guard data.count < 131072 else { throw RoutineError.invalidResult }
            data.append(byte)
        }
        guard try current() else { throw RoutineError.unsupportedAuthority }
        return data
    }

    /// Reads the authoritative `routines.state` ("active", "paused", or "archived") from NStack.
    func routineRecordState(_ scope: RoutineAuthority, binding: WorkspaceEnrollmentBinding,
                            device: RoutineMachine? = nil,
                            current: @Sendable () throws -> Bool) async throws -> String {
        try Task.checkCancellation()
        guard try current() else { throw RoutineError.unsupportedAuthority }
        let object: RoutineObject
        if scope.workspaceDevice == true {
            guard let device else { throw RoutineError.unsupportedAuthority }
            let data = try await deviceSend(device, .tableRow(table: "routines", id: scope.routine), scope: scope, current: current)
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? RoutineObject else {
                throw RoutineError.writeUnconfirmed
            }
            object = parsed
        } else {
            let base = "/api/v5/workspaces/\(scope.workspace)/apps/\(scope.app)"
            object = try await routineRequest(binding, path: base + "/tables/routines/rows/\(scope.routine)", current: current)
        }
        guard let row = object["row"] as? RoutineObject,
              row["id"] as? String == scope.routine,
              row["workspace_id"] as? String == scope.workspace,
              row["container_id"] as? String == scope.channel,
              row["deleted_at"] is NSNull,
              let state = row["state"] as? String,
              ["active", "paused", "archived"].contains(state)
        else { throw RoutineError.unsupportedAuthority }
        return state
    }

}

import RoutineStorage

extension NStackAgentClient {
    // Only host-generated requests. The bridge never accepts a URL, table or batch.
    func stepRows(binding: WorkspaceEnrollmentBinding, scope: RoutineAuthority, occurrence: String,
                  step: String, write: StepChunks.Record? = nil,
                  current: @Sendable () throws -> Bool) async throws -> [StepChunks.Record] {
        guard binding.enabled, binding.agentNpub == identity.npub, binding.origin == scope.origin,
              binding.workspaceId == scope.workspace, binding.appNpub == scope.app,
              isLowercaseUUID(occurrence), isLowercaseUUID(scope.channel), isLowercaseUUID(scope.routine)
        else { throw RoutineError.unsupportedAuthority }
        let base = "/api/v5/workspaces/\(scope.workspace)/apps/\(scope.app)"
        let state = try await routineRequest(binding, path: "/api/v4/flightdeck-pg/workspaces/\(scope.workspace)/encryption/state", current: current)
        guard state["workspace_id"] as? String == scope.workspace, state["mode"] as? String == "standard"
        else { throw RoutineError.unsupportedAuthority }
        let caps = try await routineRequest(binding, path: base + "/capabilities", current: current)
        try RoutineTool.verifyProfile(caps, requireStepData: true)

        func send(_ suffix: String, _ body: RoutineObject, isolation: isolated NStackAgentClient) async throws -> Data {
            try Task.checkCancellation()
            guard try current() else { throw RoutineError.unsupportedAuthority }
            var request = try signedRequest(binding: binding, method: "POST", pathAndQuery: base + suffix, bodyObject: body, routine: true)
            request.setValue("8", forHTTPHeaderField: "x-nstack-app-data-manifest-version")
            let (data, response) = try await session.data(for: request, delegate: NoRedirectDelegate())
            guard try current(), response.url == request.url, let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode), data.count <= 2_000_000 else { throw RoutineError.writeUnconfirmed }
            return data
        }
        if let write {
            _ = try await send("/batch", StepChunks.batch(channel: scope.channel, subject: scope.routine,
                occurrence: occurrence, step: step, attempt: write.attempt, revision: write.revision, bytes: write.bytes), isolation: self)
        }
        var rows = [RoutineObject]()
        var body: RoutineObject = ["where": [("container_id", scope.channel), ("occurrence_id", occurrence), ("step_key", step)]
            .map { ["column": $0.0, "op": "eq", "value": $0.1] }, "limit": 32]
        for _ in 0..<32 {
            let data = try await send("/tables/routine_step_data/query", body, isolation: self)
            guard let result = try JSONSerialization.jsonObject(with: data) as? RoutineObject,
                  let page = result["rows"] as? [RoutineObject] else { throw RoutineError.writeUnconfirmed }
            rows += page
            if result["has_more"] as? Bool != true {
                return try StepChunks.decode(rows, channel: scope.channel, subject: scope.routine, occurrence: occurrence, step: step)
            }
            guard let cursor = result["after"] as? String, !cursor.isEmpty else { throw RoutineError.writeUnconfirmed }
            body["after"] = cursor
        }
        throw RoutineError.writeUnconfirmed
    }
}

extension NStackAgentClient {
    static let localRoutineManifest = LocalRoutineStorage.digest

    private func localStorage(_ scope: RoutineAuthority, binding: WorkspaceEnrollmentBinding,
                              path: String, body: RoutineObject? = nil,
                              current: @Sendable () throws -> Bool) async throws -> RoutineObject {
        guard try current(), binding.enabled, binding.workspaceId == scope.workspace,
              binding.origin == scope.origin, binding.appNpub == scope.app,
              identity.npub == scope.executor, binding.agentNpub == scope.executor,
              binding.trustedAuthors.contains(scope.owner), isLowercaseUUID(scope.routine),
              isLowercaseUUID(scope.channel), try await agentKeys(binding) == nil,
              try current() else { throw RoutineError.unsupportedAuthority }
        let base = "/api/v5/workspaces/\(scope.workspace)/apps/\(scope.app)"
        var request = try signedRequest(binding: binding, method: body == nil ? "GET" : "POST",
                                        pathAndQuery: base + path, bodyObject: body, routine: true)
        request.setValue("10", forHTTPHeaderField: "x-nstack-app-data-manifest-version")
        let data = try await deviceExchange(request, current: current)
        guard let response = try JSONSerialization.jsonObject(with: data) as? RoutineObject
        else { throw RoutineError.writeUnconfirmed }
        return response
    }

    private func verifyLocalStorage(_ scope: RoutineAuthority, binding: WorkspaceEnrollmentBinding,
                                    current: @Sendable () throws -> Bool) async throws {
        let profile = try await localStorage(scope, binding: binding, path: "/capabilities", current: current)
        guard profile["contract"] as? String == "app-data-v5", profile["ready"] as? Bool == true,
              profile["manifest_version"] as? String == "10",
              profile["manifest_sha256"] as? String == Self.localRoutineManifest,
              let version = profile["storage_manifest_version"] as? String,
              let digest = profile["storage_manifest_sha256"] as? String,
              (version == "10" && digest == Self.localRoutineManifest) ||
              QuickDataStorage.supports(version: version, sha256: digest),
              let features = profile["features"] as? [String], features.contains("atomic_batch"),
              let tables = profile["tables"] as? [RoutineObject] else { throw RoutineError.storageUnavailable }
        for name in ["routine_declarations", "routine_history"] {
            let rows = tables.filter { $0["name"] as? String == name }
            guard rows.count == 1, let metadata = rows.first?["binding"] as? RoutineObject,
                  metadata["verified"] as? Bool == true, metadata["state"] as? String == "active"
            else { throw RoutineError.bindingUnavailable }
        }
    }

    func readLocalProposal(_ scope: RoutineAuthority, binding: WorkspaceEnrollmentBinding,
                           current: @Sendable () throws -> Bool) async throws -> Data {
        try await verifyLocalStorage(scope, binding: binding, current: current)
        let parent = try await localStorage(scope, binding: binding,
            path: "/tables/routines/rows/" + scope.routine, current: current)
        guard let record = parent["row"] as? RoutineObject, record["id"] as? String == scope.routine,
              record["workspace_id"] as? String == scope.workspace, record["container_id"] as? String == scope.channel,
              record["deleted_at"] is NSNull else { throw RoutineError.unsupportedAuthority }
        if record["state"] as? String == "paused" { throw ScheduleRecovery.paused }
        guard record["state"] as? String == "active" else { throw RoutineError.unsupportedAuthority }
        var key = scope.routine
        var response = try await localStorage(scope, binding: binding,
            path: "/tables/routine_declarations/rows/" + key, current: current)
        if scope.decision == scope.routine, isLowercaseUUID(scope.edition),
           let first = response["row"] as? RoutineObject, let text = first["payload"] as? String,
           let original = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? RoutineObject,
           original["version_id"] as? String != scope.edition {
            key = scope.edition
            response = try await localStorage(scope, binding: binding,
                path: "/tables/routine_declarations/rows/" + key, current: current)
        }
        guard let row = response["row"] as? RoutineObject, row["workspace_id"] as? String == scope.workspace,
              row["container_id"] as? String == scope.channel, row["id"] as? String == key,
              row["deleted_at"] is NSNull, let payload = row["payload"] as? String,
              try routineJSON(payload).utf8.count <= 65_536 else { throw RoutineError.invalidDefinition }
        return Data(payload.utf8)
    }

    func flushLocalHistory(_ scope: RoutineAuthority, binding: WorkspaceEnrollmentBinding, db: LocalAgentDatabase,
                           current: @Sendable () throws -> Bool) async throws {
        try await verifyLocalStorage(scope, binding: binding, current: current)
        for item in try db.pendingRoutineHistory(scope) {
            let insert: RoutineObject = ["kind": "insert", "table": "routine_history", "key": item.id,
                "container_id": scope.channel, "expected_row_version": "0", "data": ["payload": item.payload]]
            let reply = try await localStorage(scope, binding: binding, path: "/batch",
                body: ["client_mutation_id": item.id, "ops": [insert]], current: current)
            guard reply["status"] as? String == "committed", reply["client_mutation_id"] as? String == item.id,
                  let results = reply["results"] as? [RoutineObject], results.count == 1,
                  results.first?["table"] as? String == "routine_history",
                  let row = results.first?["row"] as? RoutineObject, row["id"] as? String == item.id,
                  row["container_id"] as? String == scope.channel, row["workspace_id"] as? String == scope.workspace,
                  let stored = row["payload"] as? String, stored.utf8.elementsEqual(item.payload.utf8)
            else { throw RoutineError.writeUnconfirmed }
            try db.confirmRoutineHistory(scope, id: item.id)
        }
    }
}
