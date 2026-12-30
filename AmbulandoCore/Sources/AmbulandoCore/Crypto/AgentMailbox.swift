import AmbulandoSyncCrypto
import Foundation

public struct AccountAgent: Codable, Identifiable, Sendable {
    public struct Spending: Codable, Sendable, Equatable {
        public let payer, state, authority: String
        public let duration, expiresAt: Int?
        public let request: String?

        public init(payer: String, state: String, authority: String, duration: Int?, expiresAt: Int?, request: String?) {
            self.payer = payer
            self.state = state
            self.authority = authority
            self.duration = duration
            self.expiresAt = expiresAt
            self.request = request
        }
    }

    public struct SpendingRequest: Codable, Sendable {
        public let v, duration, createdAt: Int
        public let owner, agent, host, payer, authority, request, action, revision: String
    }

    public var usesOpenRouter: Bool?
    public var spending: Spending?
    public var spendingRequest: SpendingRequest?

    public func acceptsSpending(snapshot: Self, authority: String, after: UInt64, now: Int) -> Bool {
        guard let change = spendingRequest, change.v == 1, status == "pending", key == profileKey,
              let number = UInt64(revision), number > after, revision == change.revision,
              owner == snapshot.owner, owner == change.owner, owner == change.payer,
              agent == snapshot.agent, agent == change.agent, host == snapshot.host, host == change.host,
              snapshot.status != "offline", base == snapshot.base, snapshot.spending?.payer == owner,
              snapshot.spending?.authority == authority, change.authority == authority,
              UUID(uuidString: request) != nil, request == change.request,
              change.createdAt <= now, change.createdAt > now - 180,
              ["approve", "renew", "revoke"].contains(change.action),
              [0, 86400, 604800, 1814400].contains(change.duration) else { return false }
        return true
    }

    public var v = 1
    public var owner, key, revision, host, agent, name, displayName, about, instructions, base, status, request, machine: String
    /// `s_` host snapshot and receipt, in both namespaces.
    public var id: String { "s_" + suffix }
    /// v1 per-host edit slot.
    public var editKey: String { "e_" + suffix }
    /// v2 owner desired profile, one per agent regardless of host.
    public var profileKey: String { Self.profileKey(agent: agent) }
    private var suffix: String { String(SHA256Hex.of(host + agent).prefix(60)) }
    public static func profileKey(agent: String) -> String { "p_" + String(SHA256Hex.of(agent.lowercased()).prefix(60)) }
    public func pendingKey(_ namespace: AgentMailbox.Namespace) -> String { namespace == .v2 ? profileKey : editKey }

    public init(owner: String, host: String, agent: String, machine: String, name: String, displayName: String,
                about: String, instructions: String, base: String, status: String, request: String) {
        self.owner = owner
        self.host = host
        self.agent = agent
        self.machine = machine
        self.name = name
        self.displayName = displayName
        self.about = about
        self.instructions = instructions
        self.base = base
        self.status = status
        self.request = request
        revision = "1"
        key = ""
        key = id
    }

    /// A v1 `e_` edit, or with `.v2` the agent's `p_` desired profile targeting this snapshot's host.
    public func pending(after previous: String, namespace: AgentMailbox.Namespace = .v1) throws -> Self {
        var edit = self
        edit.spending = nil
        edit.spendingRequest = nil
        edit.key = pendingKey(namespace)
        edit.revision = try Self.next(previous)
        edit.request = UUID().uuidString.lowercased()
        edit.status = "pending"
        return edit
    }

    public static func next(_ value: String) throws -> String {
        guard let number = UInt64(value), number < UInt64.max, String(number) == value else { throw AgentMailbox.invalid }
        return String(number + 1)
    }

    func validate(_ namespace: AgentMailbox.Namespace = .v1) throws {
        let fields = [name, displayName, about, instructions, machine]
        let credential = #"(?i)(?:nsec1[a-z0-9]{58}|sk-(?:or-v1-|proj-)?[a-z0-9_-]{24,}|-----BEGIN [A-Z ]*PRIVATE KEY-----|authorization:\s*bearer\s+\S+)"#
        guard !fields.contains(where: { $0.range(of: credential, options: .regularExpression) != nil }),
              v == 1, [owner, agent, host, base].allSatisfy({ value in
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }), let number = UInt64(revision), number > 0, revision == String(number),
        request.isEmpty || UUID(uuidString: request) != nil,
        (key == pendingKey(namespace) && status == "pending" && !request.isEmpty && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        || (key == id && (["online","offline"].contains(status) || (!request.isEmpty && ["applied","conflict","rejected"].contains(status)))),
        zip(fields, [2048, 2048, 4096, 16384, 2048])
            .allSatisfy({ $0.0.utf8.count <= $0.1 && !$0.0.utf8.contains(0) }) else { throw AgentMailbox.invalid }
    }
}

struct AccountSigner: EventSigner {
    let identity: IdentityService
    let owner: String
    func publicKeyHex() async throws -> String { owner }
    func sign(_ template: NostrEventTemplate) async throws -> NostrEvent {
        try await identity.signForBrowser(template, expectedPublicKey: owner)
    }
}

public actor AgentMailbox {
    /// v1 uses per-host `e_` edits; v2 uses one `p_` desired profile per agent. Both share `s_`.
    public enum Namespace: String, Sendable, CaseIterable {
        case v1 = "ambulando-agents-v1", v2 = "ambulando-agents-v2"
        var pendingPrefix: String { self == .v2 ? "p_" : "e_" }
    }
    static let invalid = TowerError.malformed("private agent record")
    public nonisolated let namespace: Namespace
    private let path: String
    private let owner: String
    private let identity: IdentityService
    private let client: TowerClient
    private let directory: URL
    private let managementOrigin: String

    struct Item: Codable {
        let key, revision, ciphertext, updated_at: String
    }
    struct Page: Decodable {
        let items: [Item]
        let next_after: String?
    }
    public struct State: Sendable {
        public var records = [String: AccountAgent]()
        public var seen = [String: Date]()
        public var queued = [String: AccountAgent]()
        public var deliveryFailed = false
        public init() {}
    }

    public init(origin: TowerOrigin, owner: String, identity: IdentityService, transport: HTTPTransport,
                root: URL = URL.applicationSupportDirectory, namespace: Namespace = .v1) {
        self.owner = owner
        self.identity = identity
        self.namespace = namespace
        managementOrigin = origin.description
        path = "/api/v4/user/private/" + namespace.rawValue
        client = TowerClient(origin: origin, transport: transport, signer: AccountSigner(identity: identity, owner: owner))
        // Partitioned by origin, namespace and account: v1 and v2 caches and queues never mix.
        directory = root.appendingPathComponent(SHA256Hex.of(origin.description + path + "/" + owner))
    }

    private func seal(_ value: AccountAgent) async throws -> Item {
        try value.validate(namespace)
        guard value.owner == owner else { throw Self.invalid }
        let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        let cipher = try await identity.nip44(.encrypt(peer: owner, plaintext: json), expectedPublicKey: owner)
        return Item(key: value.key, revision: value.revision, ciphertext: cipher, updated_at: "")
    }

    private func open(_ item: Item) async throws -> AccountAgent {
        let json = try await identity.nip44(.decrypt(peer: owner, payload: item.ciphertext), expectedPublicKey: owner)
        let value = try JSONDecoder().decode(AccountAgent.self, from: Data(json.utf8))
        try value.validate(namespace)
        guard value.owner == owner, value.key == item.key, value.revision == item.revision else { throw Self.invalid }
        return value
    }

    private func save<T: Encodable>(_ value: T, to file: String) throws {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: directory.appendingPathComponent(file), options: .atomic)
    }

    public func enqueue(_ edit: AccountAgent) async throws {
        guard edit.key == edit.pendingKey(namespace) else { throw Self.invalid }
        let item = try await seal(edit)
        guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent(edit.key).path) else { throw Self.invalid }
        try save(item, to: edit.key)
    }

    public func discard(_ edit: AccountAgent) throws {
        guard edit.owner == owner, edit.key == edit.pendingKey(namespace) else { throw Self.invalid }
        try FileManager.default.removeItem(at: directory.appendingPathComponent(edit.key))
    }

    private func read(_ items: [Item]) async throws -> State {
        var state = State()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for item in items {
            try Task.checkCancellation()
            guard let value = try? await open(item) else { continue }
            state.records[item.key] = value
            state.seen[item.key] = fractional.date(from: item.updated_at) ?? ISO8601DateFormatter().date(from: item.updated_at)
        }
        for file in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where file.hasPrefix(namespace.pendingPrefix) {
            let item = try JSONDecoder().decode(Item.self, from: Data(contentsOf: directory.appendingPathComponent(file)))
            let value = try await open(item)
            guard file == value.pendingKey(namespace) else { throw Self.invalid }
            state.queued[file] = value
        }
        return state
    }

    public func cached() async throws -> State {
        let data = try? Data(contentsOf: directory.appendingPathComponent("cache"))
        return try await read(data.map { try JSONDecoder().decode([Item].self, from: $0) } ?? [])
    }

    /// True once a service read or cache file exists for this partition.
    public func hasCache() -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("cache").path)
    }

    /// Reads every page, then delivers queued drafts that `deliver` allows. Drafts that are
    /// gated (for example legacy v1 edits after a host moved to v2) remain queued for review.
    public func refresh(deliver: @Sendable (AccountAgent) -> Bool = { _ in true }) async throws -> State {
        var cursor: String?
        var items = [Item]()
        repeat {
            let query = cursor.map { [URLQueryItem(name: "after", value: $0)] } ?? []
            let data = try await client.request(path: path, query: query)
            let page = try JSONDecoder().decode(Page.self, from: data)
            items += page.items
            guard items.count <= 1024, page.next_after == nil || (!page.items.isEmpty && page.next_after != cursor) else { throw Self.invalid }
            cursor = page.next_after
        } while cursor != nil
        var state = try await read(items)
        try save(items, to: "cache")
        for (key, draft) in state.queued {
            let current = state.records[key]
            if current?.request == draft.request || state.records[draft.id]?.request == draft.request {
                try discard(draft)
                state.queued[key] = nil
            } else if deliver(draft), try AccountAgent.next(current?.revision ?? "0") == draft.revision {
                do { try await put(draft) }
                catch {
                    try Task.checkCancellation()
                    state.deliveryFailed = true
                }
                // Retain until readback, including after interrupted or uncertain delivery.
            }
        }
        return state
    }

    public func put(_ value: AccountAgent) async throws {
        let item = try await seal(value)
        guard let revision = UInt64(item.revision), revision > 0 else { throw Self.invalid }
        let body = try JSONEncoder().encode(["expected_revision": String(revision - 1), "ciphertext": item.ciphertext])
        let data = try await client.request(method: "PUT", path: path + "/" + item.key, jsonBody: body)
        let result = try JSONDecoder().decode(Item.self, from: data)
        guard result.key == item.key, result.revision == item.revision, result.ciphertext == item.ciphertext else { throw Self.invalid }
    }
}

#if os(macOS)
/// Private account record. A removal advances the same CAS revision with an encrypted tombstone.
/// Access is online-only. Never restore a usable key from the roster cache.
public actor OpenRouterRecord {
    private struct Value: Codable {
        let domain, owner, revision: String
        let token: String?
    }
    private let owner, domain: String
    private let identity: IdentityService
    private let client: TowerClient
    private let path: String
    private var highest: UInt64 = 0

    public init(origin: TowerOrigin, owner: String, identity: IdentityService, transport: HTTPTransport, numes: Bool = false) {
        path = numes ? "/api/v4/user/private/ambulando-numes-v1" : "/api/v4/user/private/ambulando-openrouter-v1"
        self.owner = owner
        domain = origin.description + path + "/key"
        self.identity = identity
        client = TowerClient(origin: origin, transport: transport, signer: AccountSigner(identity: identity, owner: owner))
    }

    public func read() async throws -> (revision: UInt64, token: String?) {
        let data = try await client.request(path: path)
        let page = try JSONDecoder().decode(AgentMailbox.Page.self, from: data)
        guard page.next_after == nil, page.items.count <= 1 else { throw AgentMailbox.invalid }
        guard let item = page.items.first else {
            guard highest == 0 else { throw AgentMailbox.invalid }
            return (0, nil)
        }
        let json = try await identity.nip44(.decrypt(peer: owner, payload: item.ciphertext), expectedPublicKey: owner)
        let value = try JSONDecoder().decode(Value.self, from: Data(json.utf8))
        guard item.key == "key", value.domain == domain, value.owner == owner, value.revision == item.revision,
              let revision = UInt64(item.revision), revision > 0, revision >= highest else { throw AgentMailbox.invalid }
        highest = revision
        return (revision, value.token)
    }

    public func replace(_ token: String?, expected: UInt64) async throws {
        guard expected == highest, expected < UInt64.max else { throw AgentMailbox.invalid }
        let value = Value(domain: domain, owner: owner, revision: String(expected + 1), token: token)
        let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        let cipher = try await identity.nip44(.encrypt(peer: owner, plaintext: json), expectedPublicKey: owner)
        let body = try JSONEncoder().encode(["expected_revision": String(expected), "ciphertext": cipher])
        let data = try await client.request(method: "PUT", path: path + "/key", jsonBody: body)
        let result = try JSONDecoder().decode(AgentMailbox.Item.self, from: data)
        guard result.key == "key", result.ciphertext == cipher, result.revision == value.revision else { throw AgentMailbox.invalid }
        highest = max(highest, expected + 1)
    }
}
#endif

public typealias SignedAgentProfile = ManagementProfile

extension AgentMailbox {
    public struct ManagementRecord: Sendable {
        public let value: ManagementProfile
        public let event: NostrEvent
    }

    private var managementPath: String { "/api/v4/user/private/" + ManagementProfile.namespace }

    private func managementRecord(_ event: NostrEvent, key: String, revision: String,
                                  targets: [ManagementProfile.Target]) throws -> ManagementRecord {
        let controls = key.hasPrefix("r_") || key.hasPrefix("c_")
        let snapshot = key.hasPrefix("s_") || key.hasPrefix("r_")
        guard event.created_at > 0, event.created_at <= Int(Date().timeIntervalSince1970) + 60, event.kind == ManagementProfile.kind, event.tags == ManagementProfile.tags,
              event.content.utf8.count <= 48000, SignatureVerifier.verify(event),
              let number = UInt64(revision), String(number) == revision else { throw Self.invalid }
        for target in targets where target.origin == managementOrigin && target.owner == owner && event.pubkey == (snapshot ? target.agent : owner) {
            let expected = snapshot ? (controls ? "r_" : "s_") + String(SHA256Hex.of(target.host + target.agent).prefix(60))
                                    : (controls ? "c_" : "p_") + String(SHA256Hex.of(target.agent).prefix(60))
            if key == expected, let profile = try? ManagementProfile.parse(event.content, target: target,
                                                                          revision: number, snapshot: snapshot, controls: controls) {
                return ManagementRecord(value: profile, event: event)
            }
        }
        throw Self.invalid
    }

    private func openManagement(_ item: Item, targets: [ManagementProfile.Target]) async throws -> ManagementRecord {
        let plaintext = try await identity.nip44(.decrypt(peer: owner, payload: item.ciphertext), expectedPublicKey: owner)
        let event = try JSONDecoder().decode(NostrEvent.self, from: Data(plaintext.utf8))
        return try managementRecord(event, key: item.key, revision: item.revision, targets: targets)
    }

    private func sealedManagement(_ event: NostrEvent, key: String, revision: UInt64,
                                  target: ManagementProfile.Target) async throws -> Item {
        _ = try managementRecord(event, key: key, revision: String(revision), targets: [target])
        let json = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        let ciphertext = try await identity.nip44(.encrypt(peer: owner, plaintext: json), expectedPublicKey: owner)
        return Item(key: key, revision: String(revision), ciphertext: ciphertext, updated_at: "")
    }

    private func putManagement(_ item: Item) async throws {
        guard let revision = UInt64(item.revision), revision > 0 else { throw Self.invalid }
        let body = try JSONEncoder().encode(["expected_revision": String(revision - 1), "ciphertext": item.ciphertext])
        let data = try await client.request(method: "PUT", path: managementPath + "/" + item.key, jsonBody: body)
        let result = try JSONDecoder().decode(Item.self, from: data)
        guard result.key == item.key, result.revision == item.revision, result.ciphertext == item.ciphertext else { throw Self.invalid }
    }

    public func publishManagement(_ proof: NostrEvent, revision: UInt64, target: ManagementProfile.Target, controls: Bool = false) async throws {
        let key = (controls ? "r_" : "s_") + String(SHA256Hex.of(target.host + target.agent).prefix(60))
        try await putManagement(sealedManagement(proof, key: key, revision: revision, target: target))
    }

    public func signHomeEdit(_ edit: ManagementProfile) async throws -> NostrEvent {
        guard edit.homeEditable, edit.target.owner == owner, edit.target.origin == managementOrigin else { throw Self.invalid }
        return try await identity.signForBrowser(.init(kind: ManagementProfile.kind, tags: ManagementProfile.homeTags,
            content: edit.content()), expectedPublicKey: owner)
    }

    public func enqueueManagement(_ edit: ManagementProfile) async throws {
        guard edit.status == "pending", edit.target.owner == owner else { throw Self.invalid }
        let proof = try await identity.signForBrowser(.init(kind: ManagementProfile.kind, tags: ManagementProfile.tags,
                                                            content: edit.content()), expectedPublicKey: owner)
        let key = (edit.controls ? "c_" : "p_") + String(SHA256Hex.of(edit.target.agent).prefix(60))
        let item = try await sealedManagement(proof, key: key, revision: edit.revision, target: edit.target)
        let db = try managementDatabase()
        try db.transaction {
            try Task.checkCancellation()
            // The pending projection is also the immutable send payload. The unique key prevents a second editor replacing it.
            try db.prepare("INSERT INTO pending(slot, bytes) VALUES(?, ?)").run([.text(key), .blob(try JSONEncoder().encode(item))])
        }
    }

    private func managementDatabase() throws -> SQLiteConnection {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let db = try SQLiteConnection(path: directory.appendingPathComponent(ManagementProfile.namespace + ".sqlite").path,
                                      readOnly: false)
        try db.execute("PRAGMA synchronous=FULL")
        try db.execute("CREATE TABLE IF NOT EXISTS pending(slot TEXT PRIMARY KEY, bytes BLOB NOT NULL)")
        try db.execute("CREATE TABLE IF NOT EXISTS verified(slot TEXT PRIMARY KEY, revision TEXT NOT NULL, event TEXT NOT NULL, bytes BLOB NOT NULL)")
        return db
    }

    private func managementItems(pending: Bool) throws -> [Item] {
        let db = try managementDatabase()
        // Statement holds an unowned connection. Release builds can otherwise close it after prepare.
        return try withExtendedLifetime(db) {
            let statement = try db.prepare(pending ? "SELECT bytes FROM pending" : "SELECT bytes FROM verified")
            var items = [Item]()
            while try statement.step() { items.append(try JSONDecoder().decode(Item.self, from: statement.blob(0))) }
            return items
        }
    }

    private func remember(_ items: [Item], records: [String: ManagementRecord]) throws {
        let db = try managementDatabase()
        try db.transaction {
            for item in items {
                guard let record = records[item.key] else { throw Self.invalid }
                let old = try db.prepare("SELECT revision,event FROM verified WHERE slot=?").bind([.text(item.key)])
                if try old.step() {
                    guard let previous = UInt64(old.text(0) ?? ""), previous <= record.value.revision else { throw Self.invalid }
                    if previous == record.value.revision {
                        guard old.text(1) == record.event.id else { throw Self.invalid }
                        continue
                    }
                }
                try db.prepare("INSERT OR REPLACE INTO verified(slot,revision,event,bytes) VALUES(?,?,?,?)")
                    .run([.text(item.key), .text(item.revision), .text(record.event.id), .blob(try JSONEncoder().encode(item))])
            }
        }
    }

    public func cachedManagement(targets: [ManagementProfile.Target]) async throws -> [String: ManagementRecord] {
        var result = [String: ManagementRecord]()
        for item in try managementItems(pending: false) + managementItems(pending: true) {
            if let record = try? await openManagement(item, targets: targets) { result[item.key] = record }
        }
        return result
    }

    public func managementRecords(targets: [ManagementProfile.Target]) async throws -> [String: ManagementRecord] {
        let result = try await syncManagement(targets: targets)
        guard !result.deliveryFailed else { throw Self.invalid }
        return result.records
    }

    /// Keep verified snapshots and other agents' deliveries available if one queued PUT fails.
    public func syncManagement(targets: [ManagementProfile.Target]) async throws
        -> (records: [String: ManagementRecord], deliveryFailed: Bool) {
        guard !targets.isEmpty else { return ([:], false) }
        var deliveryFailed = false
        var records = [String: ManagementRecord]()
        var verifiedItems = [Item]()
        var cursor: String?
        var visited = Set<String>()
        repeat {
            let query = cursor.map { [URLQueryItem(name: "after", value: $0)] } ?? []
            let page = try JSONDecoder().decode(Page.self, from: await client.request(path: managementPath, query: query))
            for item in page.items {
                guard let record = try? await openManagement(item, targets: targets) else { continue }
                guard records[item.key] == nil else { throw Self.invalid }
                records[item.key] = record
                verifiedItems.append(item)
            }
            cursor = page.next_after
            if let cursor, !visited.insert(cursor).inserted { throw Self.invalid }
        } while cursor != nil
        try remember(verifiedItems, records: records)
        for item in try managementItems(pending: true) {
            let key = item.key
            guard let draft = try? await openManagement(item, targets: targets) else { continue }
            if records[key]?.event.id == draft.event.id {
                try removePending(item)
                continue
            }
            let now = Int(Date().timeIntervalSince1970)
            guard draft.event.created_at <= now, draft.value.durable || draft.event.created_at >= now - (draft.value.controls ? 180 : 86400),
                  draft.value.revision - 1 == (records[key]?.value.revision ?? 0) else {
                // Retain the encrypted draft for explicit review, never silently rebase or re-sign it.
                records["blocked-" + key] = draft
                continue
            }
            do {
                try await putManagement(item)
                records[key] = draft
            } catch {
                try Task.checkCancellation()
                deliveryFailed = true
                records["queued-" + key] = draft
                // Leave the exact encrypted draft queued until the server confirms its event ID.
            }
        }
        return (records, deliveryFailed)
    }

    private func removePending(_ item: Item) throws {
        let db = try managementDatabase()
        try db.transaction {
            let row = try db.prepare("SELECT bytes FROM pending WHERE slot=?").bind([.text(item.key)])
            guard try row.step(), try JSONDecoder().decode(Item.self, from: row.blob(0)).ciphertext == item.ciphertext
            else { throw Self.invalid }
            try db.prepare("DELETE FROM pending WHERE slot=?").run([.text(item.key)])
        }
    }

    public func discardManagement(_ draft: ManagementProfile) async throws {
        let key = (draft.controls ? "c_" : "p_") + String(SHA256Hex.of(draft.target.agent).prefix(60))
        guard let item = try managementItems(pending: true).first(where: { $0.key == key }),
              try await openManagement(item, targets: [draft.target]).value == draft else { throw Self.invalid }
        try removePending(item)
    }
}
