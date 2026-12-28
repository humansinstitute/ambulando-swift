import Foundation
import P256K
import XCTest
@testable import AmbulandoCore

/// Typed-workspace Inbox fixtures: an in-process typed Tower (App Data tables, receipts, CAS, unique keys), an in-memory space port and
/// an idempotent chat fake. Ids are the ones in Android's recorded wire so the engine's bytes can be compared one to one.
enum TypedWorld {
    static let ws = "00000000-0000-4000-8000-000000000001"
    static let app = "npub1ta047h6lta047h6lta047h6lta047h6lta047h6lta047h6lta0s7dy9fj"
    static let strategyChannel = "d0000000-0000-4000-8000-000000000041"
    static let strategyScope = "d0000000-0000-4000-8000-000000000040"
    static let origin = "https://typed.example"
    static let rickSecretHex = String(repeating: "22", count: 32)
    static let rickNpub = NostrKeys.npub(publicKeyHex: NostrKeys.publicKeyHex(secretHex: String(repeating: "22", count: 32))!)!
    static let bobNpub = NostrKeys.npub(publicKeyHex: String(repeating: "45", count: 32))!

    static func member(_ actor: String, _ npub: String, _ kind: String, _ name: String) -> MemberRecord {
        MemberRecord(workspaceId: ws, actorId: actor, npub: npub, kind: kind, displayName: name)
    }
    static let me = member("a0000000-0000-4000-8000-000000000001", TestKeys.npub, "human", "Pete")
    static let rick = member("a0000000-0000-4000-8000-000000000002", rickNpub, "agent", "Rick")
    static let bob = member("a0000000-0000-4000-8000-000000000003", bobNpub, "agent", "Bob")
    static let ann = member("a0000000-0000-4000-8000-000000000004", NostrKeys.npub(publicKeyHex: String(repeating: "14", count: 32))!, "human", "Ann")
    static let creatorDefault: Set<String> = ["channel.read", "channel.write", "channel.manage", "channel.grants.read", "channel.grants.manage", "comment.create", "task.create"]
    static let humanTables: Set<String> = ["inbox_bindings", "capture_items", "capture_selections", "capture_handoffs"]
    static let producerTables: Set<String> = ["capture_preparations", "capture_proposals", "proposal_options"]
}

extension NostrKeys {
    static func publicKeyHex(secretHex: String) -> String? {
        guard let secret = Data(hex: secretHex), let key = try? P256K.Schnorr.PrivateKey(dataRepresentation: secret) else { return nil }
        return Data(key.xonly.bytes).hex
    }
}

/// Every accepted request and message in order, shared by the Tower fake and the chat fake, so the exact bytes can be compared.
final class WireLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [[String: CoreJSON]] = []
    func append(_ entry: [String: CoreJSON]) { lock.withLock { entries.append(entry) } }
    var steps: [[String: CoreJSON]] { lock.withLock { entries } }
}

/// Tower's grants, scopes and channels for the space tests, with Tower's creator default bundle on creation.
final class MemoryTypedPort: TypedInboxPort, @unchecked Sendable {
    private let lock = NSLock()
    let members: [MemberRecord]
    let creator: MemberRecord
    private(set) var scopeList: [ScopeRecord] = []
    private(set) var channelList: [ChannelRecord] = []
    private(set) var grantMap: [String: [String: Set<String>]] = [:]
    private(set) var writes: [String] = []
    var foreign: [String: Set<String>] = [:]
    var groupGrant = false
    var hiddenScopeNames: Set<String> = []
    var failGrants = false

    init(members: [MemberRecord], creator: MemberRecord) { self.members = members; self.creator = creator }

    private func raw(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }
    func scopes() async throws -> [ScopeRecord] { lock.withLock { scopeList } }
    func channels(scopeId: String) async throws -> [ChannelRecord] { lock.withLock { channelList.filter { $0.scopeId == scopeId } } }
    func members() async throws -> [MemberRecord] { members }
    func grantsFor(_ channelId: String) -> [String: Set<String>] { lock.withLock { grantMap[channelId] ?? [:] } }
    func setGrant(_ channelId: String, _ actor: String, _ permissions: Set<String>) { lock.withLock { grantMap[channelId]?[actor] = permissions } }

    func createScope(name: String, description: String) async throws -> ScopeRecord {
        try lock.withLock {
            if hiddenScopeNames.contains(name) { throw TowerError.http(status: 409, code: "scope_name_taken", stage: nil) }
            writes.append("scope")
            let id = "b0000000-0000-4000-8000-00000000000\(scopeList.count + 1)"
            let scope = try ScopeRecord(raw: raw(["id": id, "workspace_id": TypedWorld.ws, "name": name, "kind": "custom", "description": description, "created_at": "2026-01-0\(scopeList.count + 1)"]))
            scopeList.append(scope); return scope
        }
    }

    func createChannel(scopeId: String, name: String, description: String, metadata: CoreJSON, grants: [String: Set<String>]) async throws -> ChannelRecord {
        try lock.withLock {
            writes.append("channel")
            let id = "c0000000-0000-4000-8000-00000000000\(channelList.count + 1)"
            let meta = try JSONSerialization.jsonObject(with: metadata.canonicalData())
            let channel = try ChannelRecord(raw: raw(["id": id, "workspace_id": TypedWorld.ws, "scope_id": scopeId, "name": name, "kind": "channel", "metadata": meta, "created_at": "2026-01-0\(channelList.count + 1)"]))
            channelList.append(channel)
            var bundle: [String: Set<String>] = [creator.actorId: TypedWorld.creatorDefault]
            for (k, v) in grants { bundle[k] = v }
            for (k, v) in foreign { bundle[k] = v }
            grantMap[id] = bundle
            return channel
        }
    }

    func grants(channelId: String) async throws -> [ChannelGrantBundle] {
        try lock.withLock {
            if failGrants { throw TowerError.http(status: 403, code: "forbidden", stage: nil) }
            var out = (grantMap[channelId] ?? [:]).sorted { $0.key < $1.key }.map { actor, perms in
                ChannelGrantBundle(actorId: actor, npub: members.first { $0.actorId == actor }?.npub, isGroup: false, permissions: perms)
            }
            if groupGrant { out.append(ChannelGrantBundle(actorId: nil, npub: nil, isGroup: true, permissions: ["channel.read"])) }
            return out
        }
    }

    func replaceGrant(channelId: String, actorId: String, permissions: Set<String>) async throws {
        lock.withLock { writes.append("replace:\(actorId)"); grantMap[channelId]?[actorId] = permissions }
    }
    /// Whether this fake Tower advertises and enforces conditional PATCH; false emulates a Tower that serialises row_version 1 and ignores the check.
    var conditionalPatch = true
    private(set) var versionConflicts = 0
    func readChannel(channelId: String) async throws -> VersionedChannel? {
        lock.withLock { channelList.first { $0.id == channelId }.map { VersionedChannel(channel: $0, conditionalPatch: conditionalPatch) } }
    }
    private func rewrite(_ channel: ChannelRecord, prompt: String?, version: Int) throws -> ChannelRecord {
        var object = (try JSONSerialization.jsonObject(with: channel.raw) as? [String: Any]) ?? [:]
        if let prompt { object["metadata"] = AgentChatConfig.write(channel.metadata, contextPrompt: prompt) }
        object["row_version"] = version
        return try ChannelRecord(raw: raw(object))
    }
    /// Another writer (an owner edit, a rename, anything that saves the channel) bumps the version.
    func editElsewhere(_ channelId: String, prompt: String?) throws {
        try lock.withLock {
            guard let index = channelList.firstIndex(where: { $0.id == channelId }) else { return }
            channelList[index] = try rewrite(channelList[index], prompt: prompt, version: max(channelList[index].rowVersion, 1) + 1)
        }
    }
    func saveContextPromptIfUnchanged(channel: ChannelRecord, prompt: String) async throws -> ChannelRecord {
        try lock.withLock {
            guard let index = channelList.firstIndex(where: { $0.id == channel.id }) else { throw TowerError.http(status: 404, code: "channel_not_found", stage: nil) }
            let current = channelList[index]
            guard current.rowVersion == channel.rowVersion else { versionConflicts += 1; throw ChannelVersionConflict() }
            writes.append("prompt")
            let saved = try rewrite(current, prompt: prompt, version: max(current.rowVersion, 1) + 1)
            channelList[index] = saved
            return saved
        }
    }
    func removeGrant(channelId: String, actorId: String) async throws {
        lock.withLock { writes.append("remove:\(actorId)"); grantMap[channelId]?[actorId] = nil }
    }
}

/// Idempotent typed chat by client request id, with scripted transient and permanent failures.
final class ChatFake: TypedInboxMessages, @unchecked Sendable {
    struct Sent: Equatable { let channel: String, body: String, requestId: String, signature: CoreJSON, mentions: [CoreJSON], threadId: String? }
    private let lock = NSLock()
    private(set) var sent: [Sent] = []
    private var byRequest: [String: SentTypedMessage] = [:]
    let log: WireLog
    init(log: WireLog = WireLog()) { self.log = log }
    var failSend = 0
    var refuseSend: TowerError?
    private var counter = 0
    /// Every send attempt in order (accepted or refused), for wire comparison.
    private(set) var attempts: [(Sent, refused: Bool)] = []

    func send(channelId: String, body: String, threadId: String?, requestId: String, signature: CoreJSON, mentions: [CoreJSON]) async throws -> SentTypedMessage {
        let attempt = Sent(channel: channelId, body: body, requestId: requestId, signature: signature, mentions: mentions, threadId: threadId)
        return try lock.withLock {
            if failSend > 0 { failSend -= 1; throw URLError(.notConnectedToInternet) }
            if let refuse = refuseSend { attempts.append((attempt, true)); log.append(Self.step(attempt, refused: true)); throw refuse }
            XCTAssertEqual(signature["nostr_event"]?["kind"]?.number, 33358)
            XCTAssertNotNil(signature["signer_npub"]?.text)
            attempts.append((attempt, false)); log.append(Self.step(attempt, refused: false))
            if let existing = byRequest[requestId] { return existing }
            counter += 1
            let reply = SentTypedMessage(messageId: String(format: "e0000000-0000-4000-8000-0000000000%02d", counter), threadId: threadId ?? String(format: "f0000000-0000-4000-8000-0000000000%02d", counter))
            byRequest[requestId] = reply; sent.append(attempt)
            return reply
        }
    }
    static func step(_ a: Sent, refused: Bool) -> [String: CoreJSON] {
        var step: [String: CoreJSON] = ["t": .string("message"), "channel": .string(a.channel), "body": .string(a.body), "thread_id": a.threadId.map(CoreJSON.string) ?? .null,
                                        "client_request_id": .string(a.requestId), "message_signature": a.signature, "mentions": .array(a.mentions)]
        if refused { step["expect"] = .string("refused") }
        return step
    }
    func message(channelId: String, messageId: String) async throws -> TypedMessageBrief? {
        lock.withLock { byRequest.values.first { $0.messageId == messageId }.map { TypedMessageBrief(id: messageId, body: "x", rowVersion: 1, threadId: $0.threadId) } }
    }
    func messages(channelId: String) async throws -> [TypedMessageBrief] {
        lock.withLock { sent.filter { $0.channel == channelId }.map { s in
            let r = byRequest[s.requestId]!; return TypedMessageBrief(id: r.messageId, body: s.body, rowVersion: 1, threadId: r.threadId)
        } }
    }
    func chiefOfStaffChannel(cosNpub: String) async throws -> String { "d0000000-0000-4000-8000-0000000000dd" }
    func sentCount(in channel: String) -> Int { lock.withLock { sent.filter { $0.channel == channel }.count } }
}

/// Typed App Data for one workspace as the human sees it: Tower's receipts, CAS, unique keys and append-only tables.
final class TypedTowerFake: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var rows: [String: [String: CoreJSON]] = [:]
    private var receipts: [String: (body: Data, response: Data)] = [:]
    private(set) var forbidden: [String] = []
    /// Every accepted write in order (path-relative), so the exact bytes can be compared with Android's recorded wire.
    let log: WireLog
    var profileHeaders: [String] = []
    var loseAfterMutation: String?
    var failBeforeMutation: String?
    var failPath: String?
    var offline = false
    let creatorActor: String
    init(creator: String = TypedWorld.me.actorId, log: WireLog = WireLog()) { creatorActor = creator; self.log = log }
    var wire: [[String: CoreJSON]] { log.steps }

    func table(_ name: String) -> [String: CoreJSON] { lock.withLock { rows[name] ?? [:] } }
    func row(_ table: String, _ id: String) -> CoreJSON? { lock.withLock { rows[table]?[id] } }
    func count(_ table: String) -> Int { lock.withLock { rows[table]?.count ?? 0 } }

    func seed(_ table: String, _ id: String, container: String, creator: String, data: [String: CoreJSON], record: Bool = false) {
        lock.withLock {
            if record { log.append(["t": .string("producer"), "table": .string(table), "key": .string(id), "container": .string(container), "data": .object(data)]) }
            seedLocked(table, id, container, creator, data)
        }
    }

    private func seedLocked(_ table: String, _ id: String, _ container: String, _ creator: String, _ data: [String: CoreJSON]) {
        var row = data
        for (k, v) in ["id": id, "workspace_id": TypedWorld.ws, "container_id": container, "created_by_actor_id": creator, "row_version": "1",
                       "created_at": "2026-12-01T00:00:00Z", "updated_at": "2026-12-01T00:00:00Z"] { row[k] = .string(v) }
        row["deleted_at"] = .null
        rows[table, default: [:]][id] = .object(row)
    }

    private func violates(_ table: String, _ id: String, _ data: [String: CoreJSON]) -> Bool {
        func same(_ column: String) -> Bool {
            (rows[table] ?? [:]).contains { $0.key != id && $0.value[column] != nil && $0.value[column] == data[column] && data[column] != nil }
        }
        switch table {
        case "capture_selections":
            return (rows[table] ?? [:]).contains { $0.key != id && $0.value["capture_item_id"] == data["capture_item_id"] && $0.value["processing_generation"] == data["processing_generation"] } || same("operation_id")
        case "capture_handoffs": return same("selection_id") || same("operation_id")
        case "inbox_bindings": return same("owner_actor_id")
        case "capture_items": return same("source_message_id")
        default: return false
        }
    }

    private func insertOne(_ table: String, _ key: String, _ container: String?, _ data: [String: CoreJSON]) -> CoreJSON? {
        guard rows[table]?[key] == nil, !violates(table, key, data), let container else { return nil }
        seedLocked(table, key, container, creatorActor, data)
        return rows[table]?[key]
    }

    private func updateOne(_ table: String, _ key: String, _ expected: String, _ data: [String: CoreJSON]) -> CoreJSON? {
        guard let current = rows[table]?[key], var fields = current.fields, fields["row_version"]?.text == expected,
              !["capture_selections", "capture_proposals", "proposal_options"].contains(table) else { return nil }
        for (k, v) in data { fields[k] = v }
        fields["row_version"] = .string(String(Int64(expected)! + 1))
        rows[table]?[key] = .object(fields)
        return rows[table]?[key]
    }

    private static func json(_ status: Int, _ object: [String: CoreJSON]) -> (Int, Data) { (status, (try? CoreJSON.object(object).canonicalData()) ?? Data()) }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (status, data): (Int, Data) = try lock.withLock { try handle(request) }
        if let lose = loseAfterMutationFired { loseAfterMutationFired = nil; _ = lose; throw URLError(.networkConnectionLost) }
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
    private var loseAfterMutationFired: String?

    private func handle(_ request: URLRequest) throws -> (Int, Data) {
        if offline { throw URLError(.notConnectedToInternet) }
        let path = request.url!.path
        if path.hasSuffix("/sync-encryption") { return Self.json(200, ["enabled": .bool(false)]) }
        guard let marker = path.range(of: "/apps/\(TypedWorld.app)/") else { XCTFail("unexpected path \(path)"); return Self.json(500, [:]) }
        let relative = String(path[marker.upperBound...])
        profileHeaders.append(request.value(forHTTPHeaderField: AppDataTransport.profileHeader) ?? "")
        if let failPath, relative.contains(failPath) { self.failPath = nil; throw URLError(.cannotConnectToHost) }
        let body = request.httpBody.flatMap { try? CoreJSON.parse($0) }
        let mutationId = body?["client_mutation_id"]?.text
        if let failBeforeMutation, mutationId?.contains(failBeforeMutation) == true { self.failBeforeMutation = nil; throw URLError(.cannotConnectToHost) }
        var result: (Int, Data)
        if relative == "batch", let body, let mutation = mutationId {
            if let receipt = receipts[mutation] {
                return receipt.body == request.httpBody ? (200, receipt.response) : Self.json(409, ["code": .string("mutation_id_reused")])
            }
            let snapshot = rows; var out: [CoreJSON] = []; var failure: (Int, Data)?
            for op in body["ops"]?.values ?? [] {
                guard let table = op["table"]?.text, let key = op["key"]?.text else { failure = Self.json(400, [:]); break }
                if !TypedWorld.humanTables.contains(table) { forbidden.append(table); failure = Self.json(404, ["code": .string("unavailable")]); break }
                let data = op["data"]?.fields ?? [:]
                let row = op["kind"]?.text == "insert" ? insertOne(table, key, op["container_id"]?.text, data) : updateOne(table, key, op["expected_row_version"]?.text ?? "", data)
                guard let row else { failure = Self.json(409, ["conflict": .bool(true), "code": .string("row_conflict")]); break }
                out.append(.object(["table": .string(table), "row": row]))
            }
            if let failure { rows = snapshot; return failure }
            let response = Self.json(200, ["status": .string("committed"), "results": .array(out)])
            receipts[mutation] = (request.httpBody ?? Data(), response.1)
            log.append(["t": .string("app"), "method": .string("POST"), "path": .string(relative), "body": body])
            result = response
            if let lose = loseAfterMutation, mutation.contains(lose) { loseAfterMutation = nil; loseAfterMutationFired = mutation }
            return result
        }
        if relative.hasSuffix("/query") {
            let table = String(relative.split(separator: "/")[1])
            return Self.json(200, ["rows": .array((rows[table] ?? [:]).sorted { $0.key < $1.key }.map(\.value)), "has_more": .bool(false)])
        }
        if relative.contains("/rows/") {
            let parts = relative.split(separator: "/").map(String.init)
            let table = parts[1], key = parts[3]
            if request.httpMethod == "GET" {
                if let row = rows[table]?[key] { return Self.json(200, ["row": row]) }
                return Self.json(404, ["code": .string("unavailable")])
            }
            if !TypedWorld.humanTables.contains(table) { forbidden.append(table); return Self.json(404, ["code": .string("unavailable")]) }
            guard let body, let mutation = mutationId else { return Self.json(400, [:]) }
            if let receipt = receipts[mutation] {
                return receipt.body == request.httpBody
                    ? Self.json(200, ["status": .string("committed"), "replayed": .bool(true), "row": rows[table]?[key] ?? .null]) : Self.json(409, ["code": .string("mutation_id_reused")])
            }
            let data = body["data"]?.fields ?? [:]
            let row = request.httpMethod == "POST" ? insertOne(table, key, body["container_id"]?.text, data) : updateOne(table, key, body["expected_row_version"]?.text ?? "", data)
            guard let row else { return Self.json(409, ["conflict": .bool(true), "code": .string("row_conflict"), "row": rows[table]?[key] ?? .null]) }
            receipts[mutation] = (request.httpBody ?? Data(), Data())
            log.append(["t": .string("app"), "method": .string(request.httpMethod ?? ""), "path": .string(relative), "body": body])
            result = Self.json(200, ["status": .string("committed"), "row": row])
            if let lose = loseAfterMutation, mutation.contains(lose) { loseAfterMutation = nil; loseAfterMutationFired = mutation }
            return result
        }
        XCTFail("unexpected \(relative)"); return Self.json(500, [:])
    }
}

/// One owner's typed workspace for engine tests: real SQLite store, real Schnorr signing, in-process Tower, memory space and chat.
final class TypedHarness: @unchecked Sendable {
    let log: WireLog
    let tower: TypedTowerFake
    let chat: ChatFake
    let port: MemoryTypedPort
    let store: LocalStore
    let engine: TypedPersonalInboxEngine
    let boundary: WorkspaceBoundary
    let installation: TypedInboxInstallation
    let package: TypedInboxPackage
    let identity: IdentityService
    let keys: PersonalInboxKeys
    var channelId: String { port.channelList[0].id }
    var memberMap: [String: String] { [TypedWorld.me.actorId: TypedWorld.me.npub, TypedWorld.rick.actorId: TypedWorld.rick.npub, TypedWorld.bob.actorId: TypedWorld.bob.npub] }

    /// `sharing` makes a second device of the same person: its own store and engine over the same Tower, chat and space.
    init(approved: Bool = true, directory: URL? = nil, sharing other: TypedHarness? = nil) async throws {
        log = other?.log ?? WireLog()
        tower = other?.tower ?? TypedTowerFake(log: log); chat = other?.chat ?? ChatFake(log: log)
        package = try TypedInboxPackage.bundled()
        identity = try await makeIdentity()
        let origin = try TowerOrigin(TypedWorld.origin)
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: NostrKeys.npub(publicKeyHex: String(repeating: "22", count: 32))!)
        let workspace = WorkspaceRecord(id: TypedWorld.ws, appNpub: TypedWorld.app, label: "Home", slug: nil, towerBaseURL: origin.description, role: "owner", ownerNpub: TestKeys.npub, raw: Data())
        boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        keys = try PersonalInboxKeys(boundary: boundary)
        store = try LocalStore(directory: directory ?? temporaryDirectory())
        port = other?.port ?? MemoryTypedPort(members: [TypedWorld.me, TypedWorld.rick, TypedWorld.bob], creator: TypedWorld.me)
        let client = TowerClient(origin: origin, transport: tower, signer: identity)
        installation = TypedInboxInstallation(boundary: boundary, store: store, package: package, client: client)
        if approved { try await store.writer.setState(TypedInboxInstallation.evidenceKey(boundary), "3") }
        let space = TypedInboxSpace(port: port, viewerNpub: TestKeys.npub, owner: package.ownerPermissions, chiefOfStaff: package.chiefOfStaffPermissions)
        let port = port
        engine = try TypedPersonalInboxEngine(boundary: boundary, space: space, installation: installation, messages: chat, members: { try await port.members() },
                                              signer: identity, store: store)
    }

    func uuid(_ kind: String, _ op: String) -> String { PersonalInboxProtocol.stableId(boundaryId: boundary.id, kind: kind, key: op) }

    func queueCapture(_ op: String, _ text: String = "Draft Q3 partner comparison") async throws {
        let payload = String(decoding: try CoreJSON.object(["raw_text": .string(text), "operation_id": .string(op), "captured_at": .string("2026-12-01T08:00:00Z")]).canonicalData(), as: UTF8.self)
        try await store.writer.enqueuePersonalInboxCapture(
            workspaceId: TypedWorld.ws, channelId: keys.channelId, captureId: uuid("capture-item", op), messageId: uuid("capture-message", op),
            threadId: uuid("capture-thread", op), operationId: op, body: text, payloadJson: payload, capturedAt: "2026-12-01T08:00:00Z")
    }

    @discardableResult func provision() async throws -> PersonalInboxBinding {
        try await engine.ensureProvisioned(assignedCosNpub: TypedWorld.rick.npub, assignedCosDisplayName: "Rick", runtimeKind: "autopilot", reconcileUnassigned: false)
    }
    @discardableResult func drain() async throws -> PersonalInboxDrainResult {
        try await engine.drainOutbox(assignedCosNpub: TypedWorld.rick.npub, assignedCosDisplayName: "Rick", runtimeKind: "autopilot", includeFailed: false, onlyCaptureItemId: nil)
    }
    func sync() async throws { try await engine.syncInbox(assignedCosNpub: TypedWorld.rick.npub, assignedCosDisplayName: "Rick", runtimeKind: "autopilot", provisionIfMissing: false, reconcileUnassigned: false) }
    func activeCards() async throws -> [PersonalInboxCard] { try await store.reader.personalInboxActiveCards(keys, memberNpubsByActorId: memberMap) }

    func seedProposal(for capture: PersonalInboxCapture, creator: String = TypedWorld.rick.actorId, record: Bool = false) -> PersonalInboxProposal {
        let cos = TypedWorld.rick.npub
        let proposalId = "20000000-0000-4000-8000-000000000001"
        let mention = PersonalInboxMention(type: "agent", npub: cos, label: "Rick")
        let opt1 = PersonalInboxOption(id: "10000000-0000-4000-8000-000000000001", proposalId: proposalId, optionKey: "opt_1", presentationOrder: 1, isRecommendation: true,
            isChatHandoff: false, label: "Route to #strategy", rationale: "r", actionKind: "send_channel_message", payloadVersion: 1, destinationScopeId: TypedWorld.strategyScope,
            destinationChannelId: TypedWorld.strategyChannel, destinationThreadId: nil, destinationLabel: "Strategy",
            preparedBody: "@[Rick](mention:agent:\(cos)) Please draft the brief.", preparedMentions: [mention], actionPayloadJson: "{}", referencedSourcesJson: "[]", preconditionsJson: "{}")
        let opt2 = PersonalInboxOption(id: "10000000-0000-4000-8000-000000000002", proposalId: proposalId, optionKey: "chat_cos_dm", presentationOrder: 2, isRecommendation: false,
            isChatHandoff: true, label: "Talk", rationale: nil, actionKind: "send_cos_dm_thread", payloadVersion: 1, destinationScopeId: nil, destinationChannelId: nil,
            destinationThreadId: nil, destinationLabel: "Chief of Staff DM", preparedBody: "@[Rick](mention:agent:\(cos)) Let's discuss.", preparedMentions: [mention],
            actionPayloadJson: "{}", referencedSourcesJson: "[]", preconditionsJson: "{}")
        var proposal = PersonalInboxProposal(
            id: proposalId, workspaceId: TypedWorld.ws, captureItemId: capture.id, processingGeneration: capture.processingGeneration, sourceMessageId: capture.sourceMessageId,
            sourceRowVersion: 1, assignmentRevision: 1, createdByActorId: creator, preparingActorNpub: cos, contractVersion: personalInboxContractVersion,
            skillVersion: personalInboxSkillVersion, interpretation: "Route.", commentaryMessageId: nil, topicsEvidenceJson: "[]", coverageGapsJson: "[]", contentSha256: "",
            options: [opt1, opt2])
        let digest = PersonalInboxProtocol.canonicalProposalDigest(proposal)
        proposal = PersonalInboxProposal(
            id: proposalId, workspaceId: TypedWorld.ws, captureItemId: capture.id, processingGeneration: capture.processingGeneration, sourceMessageId: capture.sourceMessageId,
            sourceRowVersion: 1, assignmentRevision: 1, createdByActorId: creator, preparingActorNpub: cos, contractVersion: personalInboxContractVersion,
            skillVersion: personalInboxSkillVersion, interpretation: "Route.", commentaryMessageId: nil, topicsEvidenceJson: "[]", coverageGapsJson: "[]", contentSha256: digest,
            options: [opt1, opt2])
        tower.seed("capture_proposals", proposalId, container: channelId, creator: creator, data: [
            "capture_item_id": .string(capture.id), "processing_generation": .string(String(capture.processingGeneration)), "source_message_id": .string(capture.sourceMessageId),
            "source_row_version": .string("1"), "assignment_revision": .string("1"), "preparing_actor_npub": .string(cos), "contract_version": .integer(Int64(personalInboxContractVersion)),
            "skill_version": .string(personalInboxSkillVersion), "interpretation": .string("Route."), "topics_evidence_json": .string("[]"), "coverage_gaps_json": .string("[]"),
            "content_sha256": .string(digest)], record: record)
        for o in [opt1, opt2] {
            tower.seed("proposal_options", o.id, container: channelId, creator: creator, data: [
                "proposal_id": .string(proposalId), "option_key": .string(o.optionKey), "presentation_order": .integer(Int64(o.presentationOrder)), "is_recommendation": .bool(o.isRecommendation),
                "is_chat_handoff": .bool(o.isChatHandoff), "label": .string(o.label), "rationale": o.rationale.map(CoreJSON.string) ?? .null, "action_kind": .string(o.actionKind),
                "payload_version": .integer(Int64(o.payloadVersion)), "destination_scope_id": o.destinationScopeId.map(CoreJSON.string) ?? .null,
                "destination_channel_id": o.destinationChannelId.map(CoreJSON.string) ?? .null, "destination_thread_id": .null, "destination_label": .string(o.destinationLabel),
                "prepared_body": .string(o.preparedBody), "prepared_mentions_json": .string(PersonalInboxProtocol.encodeMentionsJSON(o.preparedMentions)),
                "action_payload_json": .string("{}"), "referenced_sources_json": .string("[]"), "preconditions_json": .string("{}")], record: record)
        }
        return proposal
    }

    /// The captured card after a first drain and sync, ready for a selection.
    func readyCapture(_ op: String) async throws -> (PersonalInboxCapture, PersonalInboxProposal) {
        try await provision(); try await queueCapture(op); try await drain(); try await sync()
        let capture = try await activeCards().first!.capture
        return (capture, seedProposal(for: capture))
    }
}
