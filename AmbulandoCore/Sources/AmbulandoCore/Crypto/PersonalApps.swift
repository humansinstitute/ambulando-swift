import Foundation

public enum LibraryFailure: Error { case invalid, full }

private func requireLibrary(_ condition: Bool) throws {
    if !condition { throw LibraryFailure.invalid }
}

public struct AppDefinitionV1: Codable, Equatable, Sendable {
    public let id, kind, ref, name, description: String
    public let thumbnail_url, version, publisher: String?
    public let permissions: [String]

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(ref, forKey: .ref)
        try c.encode(name, forKey: .name)
        try c.encode(description, forKey: .description)
        try c.encode(thumbnail_url, forKey: .thumbnail_url)
        try c.encode(version, forKey: .version)
        try c.encode(publisher, forKey: .publisher)
        try c.encode(permissions, forKey: .permissions)
    }
}

public struct PersonalApp: Codable, Equatable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable { case active, archived, removed }
    public var definition: AppDefinitionV1
    // A present nil clears a thumbnail. An absent key inherits the definition.
    public var overrides: [String: String?]
    public var state: State
    public var order: Int
    public var id: String { definition.id }
    public var thumbnail: String? { overrides["thumbnail_url"] ?? definition.thumbnail_url }

    public static func make(kind: String, ref: String, name: String, description: String = "",
                            thumbnail: String? = nil, order: Int = 0) throws -> Self {
        var source = ref
        if ["web","nsite"].contains(kind) {
            guard var parts = URLComponents(string: ref), let host = parts.host else { throw LibraryFailure.invalid }
            parts.host = host.lowercased()
            parts.scheme = parts.scheme?.lowercased()
            if parts.port == 443 { parts.port = nil }
            if parts.path.isEmpty { parts.path = "/" }
            guard let normalized = parts.string else { throw LibraryFailure.invalid }
            source = normalized
        }
        let definition = AppDefinitionV1(id:kind + ":" + source, kind:kind, ref:source, name:name,
            description:description, thumbnail_url:thumbnail, version:nil, publisher:nil, permissions:[])
        let entry = Self(definition:definition,overrides:[:],state:.active,order:order)
        return try entry.forLibraryWrite()
    }

    public var title: String { (overrides["name"] ?? nil) ?? definition.name }
    public var summary: String { (overrides["description"] ?? nil) ?? definition.description }
    public var destination: String { (overrides["destination"] ?? nil) ?? definition.ref }

    public enum EditError: String, Error {
        case name = "Enter an app name without control characters."
        case thumbnail = "Enter a valid HTTPS thumbnail URL without credentials or secrets, or clear it."
        case destination = "Enter a valid HTTPS destination with a path and no credentials or secrets."
    }

    public func edited(name: String, description: String, destination: String, thumbnail: String) throws -> Self {
        var draft = self
        if name != title { draft.overrides["name"] = name }
        if description != summary { draft.overrides["description"] = description }
        if destination != self.destination { draft.overrides["destination"] = destination }
        if thumbnail != (self.thumbnail ?? "") {
            draft.overrides.updateValue(thumbnail.isEmpty ? nil : thumbnail, forKey: "thumbnail_url")
        }
        return try draft.forLibraryWrite()
    }

    // Keep decoded snapshots exact for revision comparisons. Older readers require a root path.
    func forLibraryWrite() throws -> Self {
        try validate()
        func bare(_ value: String) -> Bool {
            guard let host = URL(string: value)?.host else { return false }
            return value == "https://" + host
        }
        var result = self
        let d = definition
        if let url = d.thumbnail_url, bare(url) {
            result.definition = AppDefinitionV1(id: d.id, kind: d.kind, ref: d.ref, name: d.name,
                description: d.description, thumbnail_url: url + "/", version: d.version,
                publisher: d.publisher, permissions: d.permissions)
        }
        if let url = overrides["thumbnail_url"] ?? nil, bare(url) {
            result.overrides["thumbnail_url"] = url + "/"
        }
        return result
    }

    public func validate() throws {
        func text(_ s: String) -> Bool {
            !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !s.utf8.contains { $0 < 32 }
        }
        func https(_ s: String, thumbnail: Bool = false) -> Bool {
            guard let u = URL(string: s, encodingInvalidCharacters: false), let host = u.host,
                  !host.isEmpty, host == host.lowercased(), u.scheme == "https", u.port != 443,
                  u.user == nil, u.password == nil,
                  !u.path.isEmpty || (thumbnail && s == "https://" + host),
                  u.standardized.absoluteString == s else { return false }
            // Foundation preserves spellings that WHATWG collapses to another app identity.
            guard let parts = URLComponents(string:s), !parts.percentEncodedPath.split(separator:"/").contains(where: {
                let segment = String($0).removingPercentEncoding
                return segment == "." || segment == ".."
            }) else { return false }
            let labels = host.split(separator:".",omittingEmptySubsequences:false)
            if let last = labels.last(where:{ !$0.isEmpty }), last.wholeMatch(of: /[0-9]+|0x[0-9a-f]*/) != nil {
                guard labels.count == 4, labels.allSatisfy({ label in
                    guard let octet = UInt8(label) else { return false }
                    return String(octet) == label
                }) else { return false }
            }
            if let port = u.port {
                guard port <= 65535, s.hasPrefix("https://" + host + ":" + String(port) + "/") else { return false }
            }
            guard let decoded = s.removingPercentEncoding,
                  decoded.range(of: "nsec1|token=|secret=|signature=|password=",options:[.regularExpression,.caseInsensitive]) == nil else { return false }
            let sensitive = "token|pass(word)?|secret|signature|credential|api[_-]?key|^key$|^sig$|^auth$|^code$"
            if URLComponents(url:u,resolvingAgainstBaseURL:false)?.queryItems?.contains(where: {
                $0.name.range(of:sensitive,options:[.regularExpression,.caseInsensitive]) != nil
            }) == true { return false }
            return !s.contains("\\")
        }
        let d = definition
        let link = ["web","nsite"].contains(d.kind)
        try requireLibrary(link || ["file","builtin","napplet","wapp","github"].contains(d.kind))
        try requireLibrary(text(d.ref) && id == d.kind + ":" + d.ref && text(d.name) && (!link || https(d.ref)))
        try requireLibrary((0...9007199254740991).contains(order) && d.permissions.allSatisfy(text)
            && Set(d.permissions).count == d.permissions.count)
        try requireLibrary([d.version,d.publisher].compactMap { $0 }.allSatisfy(text))
        if let url = d.thumbnail_url, !https(url, thumbnail: true) { throw EditError.thumbnail }
        if d.kind == "builtin" {
            try requireLibrary(["goals","workspace-report","daily-metrics"].contains(d.ref))
        }
        if ["file","wapp","napplet"].contains(d.kind) {
            let parts = d.ref.components(separatedBy: "/")
            try requireLibrary(parts.count == 2 && UUID(uuidString: parts[0])?.uuidString.lowercased() == parts[0])
            try requireLibrary(d.kind == "file" ? UUID(uuidString: parts[1])?.uuidString.lowercased() == parts[1]
                : parts[1].wholeMatch(of: /[a-zA-Z0-9._-]+/) != nil)
        }
        if d.kind == "github" {
            try requireLibrary(d.ref.wholeMatch(of: /^[a-z0-9][a-z0-9._-]*(\/[a-z0-9][a-z0-9._-]*){2}$/) != nil
                && d.publisher == d.ref.components(separatedBy: "/").first
                && d.version?.wholeMatch(of: /^(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2}$/) != nil)
        }
        for (key,value) in overrides {
            switch key {
            case "name": guard text(value ?? "") else { throw EditError.name }
            case "description": try requireLibrary(value != nil)
            case "destination": guard link && https(value ?? "") else { throw EditError.destination }
            case "thumbnail_url": if let value, !https(value, thumbnail: true) { throw EditError.thumbnail }
            default: throw LibraryFailure.invalid
            }
        }
    }
}

struct PersonalLibrary: Codable, Equatable, Sendable {
    let schema: Int
    let service, owner, namespace, key, revision, op_id: String
    let entries: [PersonalApp]

    func validate() throws {
        try requireLibrary(Set(entries.map(\.id)).count == entries.count)
        for entry in entries { try entry.validate() }
    }

    enum Intent { case explicit, uncertain, imposed, agent }
    func migrate(_ candidates: [(Intent, PersonalApp)]) throws -> (entries: [PersonalApp], review: [PersonalApp]) {
        try validate()
        var result = entries, review = [PersonalApp]()
        let eligible = candidates.filter { $0.0 != .agent && $0.0 != .imposed }
        for (id, group) in Dictionary(grouping: eligible, by: { $0.1.id }) {
            let old = entries.first { $0.id == id }
            guard old?.state != .removed, let first = group.first else { continue }
            let candidate = old ?? first.1
            if (try? candidate.validate()) == nil || group.contains(where: { $0.0 != .explicit || $0.1 != candidate }) {
                review += group.map { $0.1 }
            } else if old == nil { result.append(candidate) }
        }
        return (result.sorted { ($0.order,$0.id) < ($1.order,$1.id) }, review)
    }
}

actor PersonalAppSync {
    static let namespace = "ambulando_apps_v1"
    private let path = "/api/v4/user/private/" + namespace
    private let client: TowerClient
    private let identity: IdentityService
    private let hex, owner, service: String
    private typealias Item = AgentMailbox.Item
    enum Result { case saved(PersonalLibrary), review(PersonalLibrary) }

    init(origin: TowerOrigin, hex: String, identity: IdentityService, transport: HTTPTransport) throws {
        guard !origin.isFips, let npub = NostrKeys.npub(publicKeyHex: hex) else { throw LibraryFailure.invalid }
        self.hex = hex
        self.owner = npub
        self.service = origin.description
        self.identity = identity
        client = TowerClient(origin: origin, transport: transport, signer: AccountSigner(identity: identity, owner: hex))
    }

    nonisolated func document(_ revision: String, _ op: String, _ entries: [PersonalApp]) -> PersonalLibrary {
        PersonalLibrary(schema: 1, service: service, owner: owner, namespace: Self.namespace,
                        key: "library", revision: revision, op_id: op, entries: entries)
    }

    private func open(_ item: Item) async throws -> PersonalLibrary {
        guard item.key == "library", let number = UInt64(item.revision), number > 0,
              String(number) == item.revision, item.revision.count <= 18 else { throw LibraryFailure.invalid }
        let json = try await identity.nip44(.decrypt(peer: hex, payload: item.ciphertext), expectedPublicKey: hex)
        let bytes = Data(json.utf8)
        let value = try JSONDecoder().decode(PersonalLibrary.self, from: bytes)
        try requireLibrary(value == document(item.revision, value.op_id, value.entries)
            && UUID(uuidString: value.op_id)?.uuidString.lowercased() == value.op_id)
        try value.validate()
        // Don't silently discard unrecognized fields or insert missing nullable keys on the next edit.
        let encoded = try JSONEncoder().encode(value)
        let original = try JSONSerialization.jsonObject(with: bytes) as? NSDictionary
        try requireLibrary(try original?.isEqual(JSONSerialization.jsonObject(with: encoded)) == true)
        return value
    }

    func read() async throws -> PersonalLibrary {
        var cursor = "", count = 0
        var found: PersonalLibrary?
        while true {
            try Task.checkCancellation()
            let query = cursor.isEmpty ? [] : [URLQueryItem(name: "after", value: cursor)]
            let data = try await client.request(path: path, query: query)
            let page = try JSONDecoder().decode(AgentMailbox.Page.self, from: data)
            count += page.items.count
            try requireLibrary(page.items.count <= 16 && count <= 1024)
            for item in page.items where item.key == "library" {
                try requireLibrary(found == nil)
                found = try await open(item)
            }
            guard let next = page.next_after else {
                try Task.checkCancellation()
                return found ?? document("0", "", [])
            }
            try requireLibrary(!page.items.isEmpty && next > cursor && next.wholeMatch(of: /^[a-z0-9][a-z0-9_-]{0,63}$/) != nil)
            cursor = next
        }
    }

    func save(base: PersonalLibrary, entries: [PersonalApp], operation: UUID, readding: Set<String> = []) async throws -> Result {
        guard base == document(base.revision, base.op_id, base.entries),
              let n = UInt64(base.revision), String(n) == base.revision, n < 999999999999999999 else { throw LibraryFailure.invalid }
        let next = document(String(n + 1), operation.uuidString.lowercased(),
                            try entries.map { try $0.forLibraryWrite() }.sorted { ($0.order,$0.id) < ($1.order,$1.id) })
        try next.validate()
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id,$0) })
        for previous in base.entries {
            guard let replacement = byID[previous.id],
                  previous.state != .removed || replacement == previous || readding.contains(previous.id)
            else { throw LibraryFailure.invalid }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let bytes = try encoder.encode(next)
        guard bytes.count <= 65535 else { throw LibraryFailure.full }
        let current = try await read()
        if current == next { return .saved(current) }
        guard current == base else { return .review(current) }
        let cipher = try await identity.nip44(.encrypt(peer: hex, plaintext: String(decoding: bytes, as: UTF8.self)), expectedPublicKey: hex)
        let body = try encoder.encode(["expected_revision":base.revision,"ciphertext":cipher])
        try Task.checkCancellation()
        do {
            let data = try await client.request(method: "PUT", path: path + "/library", jsonBody: body)
            let item = try JSONDecoder().decode(Item.self, from: data)
            try requireLibrary(item.ciphertext == cipher)
            let accepted = try await open(item)
            try requireLibrary(accepted == next)
            return .saved(accepted)
        } catch TowerError.http(status: 409, code: _, stage: _) {
            let remote = try await read()
            return remote == next ? .saved(remote) : .review(remote)
        }
    }
}
