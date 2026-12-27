import Foundation
import CoreFoundation

/// One capability per document or authenticated job. Only the host constructs paths.
public struct QuickDataStore: Sendable {
    public typealias Exchange = @Sendable (String, String, Data?) async throws -> Data
    private typealias Object = [String: Any]
    private let workspace, app, actorNpub, channel, file: String
    private let revision: String?
    private let exchange: Exchange
    private let invalid = QuickDataBridge.Failure.invalid

    public init(workspace: String, app: String, actorNpub: String, channel: String,
                file: String, revision: String?, exchange: @escaping Exchange) {
        self.workspace = workspace
        self.app = app
        self.actorNpub = actorNpub
        self.channel = channel
        self.file = file
        self.revision = revision
        self.exchange = exchange
    }

    private func call(_ method: String, _ path: String, _ body: Object? = nil) async throws -> Object {
        try Task.checkCancellation()
        let bytes = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let data = try await exchange(method, path, bytes)
        if data.isEmpty, method == "DELETE" { return [:] }
        guard let result = try JSONSerialization.jsonObject(with: data) as? Object else { throw invalid }
        return result
    }

    // The v4 /object response carries MIME on the returned storage object.
    // Older heads can carry it directly on the file or current version.
    private func validateHTMLHead(_ head: Object, response: Object) throws {
        func optionalObject(_ value: Any?) throws -> Object? {
            guard let value, !(value is NSNull) else { return nil }
            guard let fields = value as? Object else { throw invalid }
            return fields
        }
        let version = try optionalObject(head["current_version"])
        let current = (head["current_version_id"] ?? version?["id"]) as? String
        guard revision == nil || current == revision,
              version == nil || (current != nil && version?["id"] as? String == current),
              version?["file_id"] == nil || version?["file_id"] as? String == file,
              version?["workspace_id"] == nil || version?["workspace_id"] as? String == workspace else { throw invalid }

        let payload = try optionalObject(response["object"])
        let link = try optionalObject(head["object"])
        let storage = try optionalObject(link?["storage_object"])
        if response["object"] != nil || link != nil || version?["storage_object_id"] != nil {
            guard let id = head["storage_object_id"] as? String, UUID(uuidString: id) != nil,
                  response["object"] == nil || payload?["object_id"] as? String == id,
                  link == nil || link?["object_id"] as? String == id,
                  storage == nil || storage?["object_id"] as? String == id,
                  version?["storage_object_id"] == nil || version?["storage_object_id"] as? String == id else { throw invalid }
        }

        guard payload?["content_type"] != nil || head["content_type"] != nil || version?["content_type"] != nil else { throw invalid }
        for value in [payload, head, version, storage].compactMap({ $0?["content_type"] }) {
            guard let mime = value as? String,
                  mime.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first == "text/html"
            else { throw invalid }
        }
    }

    public func execute(_ op: QuickDataBridge.Operation) async throws -> Data {
        guard [workspace, channel, file].allSatisfy({ UUID(uuidString: $0)?.uuidString.lowercased() == $0 }) else { throw invalid }
        let base = "/api/v4/flightdeck-pg/workspaces/\(workspace)"
        let root = "/api/v5/workspaces/\(workspace)/apps/\(app)"
        let protection = try await call("GET", base + "/sync-encryption")
        func absent(_ key: String) -> Bool { protection[key] == nil || protection[key] is NSNull }
        guard let enabled = protection["enabled"] as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID(),
              !enabled.boolValue, absent("epoch"), absent("protocol"),
              absent("my_keys") || (protection["my_keys"] as? [Any])?.isEmpty == true else { throw invalid }
        let caps = try await call("GET", root + "/capabilities")
        guard caps["contract"] as? String == "app-data-v5", caps["app_slug"] as? String == "ambulando",
              caps["manifest_version"] as? String == "11",
              let profile = caps["read_profile"] as? Object, profile["verified"] as? Bool == true,
              profile["version"] as? String == "11",
              profile["selection"] as? String == "x-nstack-app-data-manifest-version",
              let tables = caps["tables"] as? [Object],
              QuickDataStorage.supports(version: caps["storage_manifest_version"] as? String, sha256: caps["storage_manifest_sha256"] as? String),
              caps["manifest_sha256"] as? String == QuickDataStorage.digest,
              caps["ready"] as? Bool == true else { throw invalid }
        for table in ["quick_data_values", "quick_data_responses"] {
            let entries = tables.filter { $0["name"] as? String == table }
            guard entries.count == 1, let binding = entries.first?["binding"] as? Object,
                  binding["state"] as? String == "active", binding["verified"] as? Bool == true else { throw invalid }
        }
        let me = try await call("GET", base + "/me")
        guard let actor = me["actor"] as? Object, actor["npub"] as? String == actorNpub,
              let owner = (actor["actor_id"] ?? actor["id"]) as? String, UUID(uuidString: owner) != nil else { throw invalid }
        let object = try await call("GET", base + "/files/" + file + "/object")
        guard let head = object["file"] as? Object, head["workspace_id"] as? String == workspace,
              head["id"] as? String == file, head["channel_id"] as? String == channel,
              head["record_state"] as? String == "active",
              head["deleted_at"] == nil || head["deleted_at"] is NSNull,
              head["archived_at"] == nil || head["archived_at"] is NSNull else { throw invalid }
        try validateHTMLHead(head, response: object)

        let collection: String?
        switch op {
        case .list(let name): collection = name
        case .add(let name, _), .changeOwn(let name, _, _, _): collection = name
        default: collection = nil
        }
        let label = collection == nil ? "item_key" : "collection_name"
        let table = collection == nil ? "quick_data_values" : "quick_data_responses"
        let path = root + "/tables/" + table
        func encode(_ value: Any) throws -> Data {
            try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
        }
        func project(_ row: Object) throws -> Object {
            guard row["container_id"] as? String == channel, row["artefact_id"] as? String == file,
                  let key = row[label] as? String, collection == nil || key == collection,
                  let id = row["id"] as? String, UUID(uuidString: id)?.uuidString.lowercased() == id,
                  let author = row["created_by_actor_id"] as? String, UUID(uuidString: author) != nil,
                  let payload = row["payload_json"] as? String, payload.utf8.count <= 32768,
                  let raw = row["row_version"], let version = Int64(String(describing: raw)),
                  (1...9007199254740991).contains(version) else { throw invalid }
            let value = try JSONSerialization.jsonObject(with: Data(payload.utf8), options: .fragmentsAllowed)
            guard collection == nil || value is Object else { throw invalid }
            return ["id":id, "key":key, "mine":author == owner, "createdBy":author, "version":version, "data":value]
        }
        var filters = ["container_id":channel, "artefact_id":file]
        if let collection { filters[label] = collection }
        switch op {
        case .get(let key), .set(let key, _, _): filters[label] = key
        case .changeOwn(_, let id, _, _):
            guard UUID(uuidString: id)?.uuidString.lowercased() == id else { throw invalid }
            filters["id"] = id
        default: break
        }
        var rows = [Object]()
        var query: Object = ["where":filters.map { ["column":$0.key, "op":"eq", "value":$0.value] },
                             "order":[["column":"id","direction":"asc"]], "limit":100]
        let needsRead: Bool
        if case .add = op { needsRead = false } else { needsRead = true }
        if needsRead {
            var seen = Set<String>()
            while true {
                let page = try await call("POST", path + "/query", query)
                guard let items = page["rows"] as? [Object], let more = page["has_more"] as? Bool,
                      page["reset_required"] as? Bool != true, page["access_changed"] as? Bool != true,
                      rows.count + items.count <= 2000 else { throw invalid }
                for item in items {
                    guard filters.allSatisfy({ item[$0.key] as? String == $0.value }) else { throw invalid }
                    if item["deleted_at"] as? String == nil { rows.append(try project(item)) }
                }
                if !more { break }
                guard !items.isEmpty, let cursor = page["after"] as? String, seen.insert(cursor).inserted else { throw invalid }
                query["after"] = cursor
            }
        }
        if case .list = op { return try encode(rows) }
        guard rows.count <= 1 else { throw invalid }
        let prior = rows.first
        let name: String, payload: Data?, version: Int64
        switch op {
        case .get: return try encode(prior as Any? ?? NSNull())
        case .list: throw invalid
        case .add(let key, let bytes): (name, payload, version) = (key, bytes, 0)
        case .set(let key, let v, let bytes): (name, payload, version) = (key, bytes, v)
        case .changeOwn(let key, _, let v, let bytes):
            guard prior?["mine"] as? Bool == true else { throw invalid }
            (name, payload, version) = (key, bytes, v)
        }
        guard version == (prior?["version"] as? Int64 ?? 0) else { throw QuickDataBridge.Failure.conflict }
        let id = prior?["id"] as? String ?? UUID().uuidString.lowercased()
        var body: Object = ["client_mutation_id":UUID().uuidString.lowercased(), "expected_row_version":String(version)]
        if let payload {
            var fields = ["payload_json":String(decoding: payload, as: UTF8.self)]
            if prior == nil {
                fields[label] = name
                fields["artefact_id"] = file
                body["container_id"] = channel
            }
            body["data"] = fields
        }
        let method = payload == nil ? "DELETE" : prior == nil ? "POST" : "PATCH"
        let target = path + "/rows/" + id
        var result = try await call(method, target, body)
        guard payload != nil else { return Data("null".utf8) }
        if result["row"] == nil { result = try await call("GET", target) }
        guard let row = result["row"] as? Object, row["deleted_at"] as? String == nil, row["id"] as? String == id, row[label] as? String == name else { throw invalid }
        let saved = try project(row)
        guard row["payload_json"] as? String == (body["data"] as? [String:String])?["payload_json"],
              saved["version"] as? Int64 == version + 1, collection == nil || saved["mine"] as? Bool == true else { throw invalid }
        return try encode(saved)
    }
}
