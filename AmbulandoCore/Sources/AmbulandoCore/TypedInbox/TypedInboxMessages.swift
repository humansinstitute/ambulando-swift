import Foundation

public struct SentTypedMessage: Sendable, Equatable {
    public let messageId: String
    public let threadId: String
    public init(messageId: String, threadId: String) { self.messageId = messageId; self.threadId = threadId }
}

public struct TypedMessageBrief: Sendable, Equatable {
    public let id: String, body: String, rowVersion: Int64, threadId: String?
    public init(id: String, body: String, rowVersion: Int64, threadId: String?) { self.id = id; self.body = body; self.rowVersion = rowVersion; self.threadId = threadId }
}

/// The typed chat operations the Inbox needs; the production adapter signs them against the workspace, tests use memory.
public protocol TypedInboxMessages: Sendable {
    /// Idempotent by `requestId`: a repeat returns the same message. A nil `threadId` starts a new thread.
    func send(channelId: String, body: String, threadId: String?, requestId: String, signature: CoreJSON, mentions: [CoreJSON]) async throws -> SentTypedMessage
    func message(channelId: String, messageId: String) async throws -> TypedMessageBrief?
    func messages(channelId: String) async throws -> [TypedMessageBrief]
    /// The existing direct conversation with the Chief of Staff, created when absent.
    func chiefOfStaffChannel(cosNpub: String) async throws -> String
}

/// Typed chat for the Inbox: idempotent sends by client request id, and the canonical direct conversation with the Chief of Staff.
public struct TowerTypedInboxMessages: TypedInboxMessages {
    let api: TowerAPI
    let workspaceId: String
    let appNpub: String
    let viewerNpub: String

    public init(api: TowerAPI, workspaceId: String, appNpub: String, viewerNpub: String) {
        self.api = api; self.workspaceId = workspaceId; self.appNpub = appNpub; self.viewerNpub = viewerNpub
    }

    static func sendBody(body: String, threadId: String?, requestId: String, signature: CoreJSON, mentions: [CoreJSON]) -> CoreJSON {
        var o: [String: CoreJSON] = ["body": .string(body), "client_request_id": .string(requestId), "message_signature": signature]
        if let threadId { o["thread_id"] = .string(threadId) } else { o["create_thread"] = .bool(true) }
        if !mentions.isEmpty { o["mentions"] = .array(mentions) }
        return .object(o)
    }

    public func send(channelId: String, body: String, threadId: String?, requestId: String, signature: CoreJSON, mentions: [CoreJSON]) async throws -> SentTypedMessage {
        let payload = try Self.sendBody(body: body, threadId: threadId, requestId: requestId, signature: signature, mentions: mentions).canonicalData()
        let data = try await api.client.request(method: "POST", path: try TowerAPI.base(workspaceId) + "/channels/" + TowerAPI.uuid(channelId) + "/messages",
                                                appNpub: appNpub, jsonBody: payload)
        let reply = try CoreJSON.parse(data)
        guard let row = reply["message"] else { throw TowerError.malformed("message") }
        let message = try MessageRecord(raw: row.canonicalData())
        guard message.workspaceId == workspaceId, message.channelId == channelId else { throw TowerError.malformed("message") }
        guard let thread = message.threadId ?? reply["thread"]?["id"]?.text?.lowercased() else { throw TowerError.malformed("message thread") }
        return SentTypedMessage(messageId: message.id, threadId: thread)
    }

    public func message(channelId: String, messageId: String) async throws -> TypedMessageBrief? {
        try await messages(channelId: channelId).first { $0.id == messageId }
    }

    public func messages(channelId: String) async throws -> [TypedMessageBrief] {
        var out: [TypedMessageBrief] = [], cursor: String?, pages = 0
        repeat {
            pages += 1
            guard pages <= 50 else { throw TowerError.listLimitReached("messages") }
            let page = try await api.messagesPage(workspaceId: workspaceId, appNpub: appNpub, channelId: channelId, cursor: cursor)
            out += page.messages.filter { !$0.deleted }.map { TypedMessageBrief(id: $0.id, body: $0.body, rowVersion: Int64($0.rowVersion), threadId: $0.threadId) }
            cursor = page.nextCursor
        } while cursor != nil
        return out
    }

    public func chiefOfStaffChannel(cosNpub: String) async throws -> String {
        let wanted = Set([viewerNpub, cosNpub])
        let scopes = try await api.scopes(workspaceId: workspaceId, appNpub: appNpub).filter { $0.kind == "dm" && !$0.recordStateIsRemoved }
        func isPair(_ channel: ChannelRecord) -> Bool {
            guard channel.kind == "dm", !channel.recordStateIsRemoved,
                  let raw = (try? JSONSerialization.jsonObject(with: channel.raw)) as? [String: Any], raw["archived_at"] as? String == nil,
                  let people = raw["participant_npubs"] as? [String] else { return false }
            return Set(people) == wanted
        }
        for scope in scopes {
            if let found = try await api.channels(workspaceId: workspaceId, scopeId: scope.id, appNpub: appNpub).first(where: isPair) { return found.id }
        }
        let scope: ScopeRecord
        if let existing = scopes.first { scope = existing } else {
            let data = try await api.client.request(method: "POST", path: try TowerAPI.base(workspaceId) + "/scopes", appNpub: appNpub,
                jsonBody: try CoreJSON.object(["name": .string("DMs"), "description": .string("Direct message conversations"), "kind": .string("dm")]).canonicalData())
            guard let row = try CoreJSON.parse(data)["scope"] else { throw TowerError.malformed("scope") }
            scope = try ScopeRecord(raw: row.canonicalData())
        }
        let participants = Array(wanted).sorted()
        let body: CoreJSON = .object(["name": .string("DM: \(cosNpub)"), "description": .string("dm:" + participants.joined(separator: "|")),
                                      "kind": .string("dm"), "participant_npubs": .array(participants.map(CoreJSON.string))])
        let data = try await api.client.request(method: "POST", path: try TowerAPI.base(workspaceId) + "/scopes/" + TowerAPI.uuid(scope.id) + "/channels",
                                                appNpub: appNpub, jsonBody: try body.canonicalData())
        guard let row = try CoreJSON.parse(data)["channel"] else { throw TowerError.malformed("channel") }
        let channel = try ChannelRecord(raw: row.canonicalData())
        guard isPair(channel) else { throw TowerError.malformed("channel") }
        return channel.id
    }
}
