import Foundation

/// Typed PG 4.7. Build a new wire object from structural fields only, before NIP-98 signs it.
/// Never interpret arbitrary JSON as a pre-sealed request.
extension TowerClient {
    func typedContent(method: String, rest: String, body: Data?, scope: WorkspaceKeyScope,
                      app: String?, localId: String?) async throws -> Data? {
        let parts = rest.split(separator: "/").map(String.init)
        let create = method == "POST"
        let failure = SyncEncryptionError.unsupported
        if method == "DELETE", body == nil, parts.count == 2, lowerUUID(parts[1]) != nil,
           ["tasks","docs","files","file-folders","threads","reactions"].contains(parts[0]) { return nil }
        if method == "DELETE", body == nil, parts.count == 4, ["docs","files"].contains(parts[0]),
           parts[2] == "comments", lowerUUID(parts[1]) != nil, lowerUUID(parts[3]) != nil { return nil }
        guard let body, let input = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              create || method == "PATCH", !parts.isEmpty else { throw failure }
        var wire: [String: Any] = [:]
        var plain: [String: Any] = ["v": 1]
        var type = "", parent = "", field = ""
        var id = lowerUUID(localId) ?? lowerUUID(input["client_request_id"] as? String) ?? UUID().uuidString.lowercased()
        if create, localId != nil, lowerUUID(localId) == nil { throw failure }
        func copyIDs(_ keys: [String]) throws {
            for key in keys where input[key] != nil {
                if input[key] is NSNull { wire[key] = NSNull(); continue }
                guard let uuid = lowerUUID(input[key] as? String) else { throw failure }
                wire[key] = uuid
            }
        }
        func version() throws {
            guard let v = flexibleInt(input["row_version"]), v > 0 else { throw failure }
            wire["row_version"] = v
        }
        if parts[0] == "edit-leases", create,
           (parts == ["edit-leases","acquire"] || (parts.count == 3 && lowerUUID(parts[1]) != nil && ["renew","release"].contains(parts[2]))) {
            guard Set(input.keys).isSubset(of: ["entity_type","entity_id","ttl_seconds","document_edit_protocol","editor_session_id","takeover","expected_lease_id","lease_token"]) else { throw failure }
            if parts.count == 2 {
                guard input["entity_type"] as? String == "document", lowerUUID(input["entity_id"] as? String) != nil,
                      input["ttl_seconds"] is Int else { throw failure }
                guard input["lease_token"] == nil, input["takeover"] == nil || input["takeover"] is Bool else { throw failure }
                if let proto = input["document_edit_protocol"] {
                    guard [TowerAPI.documentEditProtocol, TowerAPI.concurrentDocumentEditProtocol].contains(proto as? String) else { throw failure }
                }
                for key in ["editor_session_id","expected_lease_id"] where input[key] != nil {
                    guard lowerUUID(input[key] as? String) != nil else { throw failure }
                }
            } else {
                guard Set(input.keys).isSubset(of: ["lease_token","ttl_seconds"]), input["lease_token"] is String, input["ttl_seconds"] == nil || input["ttl_seconds"] is Int else { throw failure }
            }
            return body
        }
        if create, parts.count == 5, parts[0] == "docs", parts[2] == "recoveries",
           lowerUUID(parts[1]) != nil, lowerUUID(parts[3]) != nil {
            if parts[4] == "discard", input.isEmpty { return body }
            if parts[4] == "promote", Set(input.keys) == ["row_version","base_body_sha256_hex","lease_token"] { return body }
        }
        if parts.count == 3, lowerUUID(parts[1]) != nil, create {
            parent = parts[1].lowercased()
            switch (parts[0],parts[2]) {
            case ("tasks","state"):
                guard let state = input["state"] as? String, TaskState(rawValue: state) != nil else { throw failure }
                wire["state"] = state
                if input["row_version"] != nil { try version() }
                return try rawJSON(wire)
            case ("files","versions"):
                try copyIDs(["storage_object_id","base_version_id","client_mutation_id"])
                guard wire["storage_object_id"] != nil else { throw failure }
                return try rawJSON(wire)
            case ("channels","tasks"): type = "task"; field = "title"
            case ("channels","docs"): type = "doc"; field = "title"
            case ("channels","files"): type = "filemeta"; field = "display_name"
            case ("channels","file-folders"): type = "folder"; field = "title"
            case ("channels","threads"):
                guard input["adopt_source_message"] == nil else { throw failure }
                type = "thread"; field = "title"
                try copyIDs(["source_message_id"])
            case ("tasks","comments"), ("docs","comments"), ("files","comments"):
                type = "comment"; field = "body"
                if parts[0] == "files" {
                    for key in ["anchor","file_version_id","client_request_id"] { plain[key] = input[key] }
                }
                try copyIDs(parts[0] == "tasks" ? ["thread_id"] : ["parent_comment_id"])
            default: throw failure
            }
        } else if create, parts == ["reactions"] {
            guard let target = lowerUUID(input["target_id"] as? String), let kind = input["target_type"] as? String,
                  ["message","task","task_comment","doc","doc_comment","file","file_comment"].contains(kind) else { throw failure }
            parent = target; type = "reaction"; field = "emoji"
            wire = ["target_type":kind,"target_id":target]
        } else if !create, parts.count == 4, ["docs","files"].contains(parts[0]), parts[2] == "comments",
                  input["body"] == nil, let status = input["comment_status"] as? String, ["open","resolved"].contains(status) {
            try version()
            wire["comment_status"] = status
            return try rawJSON(wire)
        } else if !create, parts.count == 2, let record = lowerUUID(parts[1]), let app,
                  let kind = ["tasks":"task","threads":"thread","docs":"doc","files":"file"][parts[0]] {
            id = record
            field = kind == "file" ? "display_name" : "title"
            type = kind == "file" ? "filemeta" : kind
            if ["doc","filemeta"].contains(type), input[field] == nil, input["storage_object_id"] == nil,
               Set(input.keys).isSubset(of: ["archived","folder_id","row_version"]) {
                try version()
                if let archived = input["archived"] as? Bool { wire["archived"] = archived }
                if type == "filemeta" { try copyIDs(["folder_id"]) }
                guard wire.count > 1 else { throw failure }
                return try rawJSON(wire)
            }
            if type == "task", input["title"] == nil, input["description"] == nil, input["metadata"] == nil {
                try version()
            } else {
                guard input[field] is String || (type == "task" && input["description"] != nil) || input["metadata"] != nil else { throw failure }
                let data = try await request(path: TowerAPI.base(scope.workspaceId) + rest, appNpub: app)
                guard let result = try JSONSerialization.jsonObject(with: data) as? [String:Any],
                      let row = result[kind] as? [String:Any], row["id"] as? String == record,
                      let channel = lowerUUID(row["channel_id"] as? String), let current = flexibleInt(row["row_version"]) else { throw failure }
                parent = channel
                wire["row_version"] = flexibleInt(input["row_version"]) ?? current
                for key in [field,"description","metadata"] { plain[key] = row[key] }
                plain["mime"] = row["content_type"]
                plain["size"] = row["size_bytes"]
                if type == "doc" {
                    if let available = input["base_available"], !(available is Bool) { throw failure }
                    if let hash = input["base_body_sha256_hex"] {
                        guard let hex = hash as? String, hex.count == 64, hex.allSatisfy(\.isHexDigit) else { throw failure }
                    }
                    for key in ["lease_token","base_available","base_body_sha256_hex"] { wire[key] = input[key] }
                    try copyIDs(["base_version_id","editor_session_id"])
                }
            }
        } else { throw failure }

        if type == "task" {
            if let priority = input["priority"] as? String {
                guard TaskPriority(rawValue: priority) != nil else { throw failure }
                wire["priority"] = priority
            }
            if create, let state = input["state"] as? String {
                guard TaskState(rawValue: state) != nil else { throw failure }
                wire["state"] = state
            }
            if let assigned = input["assigned_to_npub"] {
                guard assigned is NSNull || NostrKeys.isValidNpub(assigned as? String ?? "") else { throw failure }
                wire["assigned_to_npub"] = assigned
            }
            try copyIDs(["thread_id","client_request_id"])
            if parent.isEmpty {
                guard wire.count > 1 else { throw failure }
                return try rawJSON(wire)
            }
        }
        if type == "task", let metadata = input["metadata"] as? [String:Any] {
            if let parentTask = metadata["parent_task_id"] {
                guard parentTask is NSNull || lowerUUID(parentTask as? String) != nil else { throw failure }
                wire["parent_task_id"] = parentTask
            }
            if let predecessors = metadata["predecessor_task_ids"] {
                guard let ids = predecessors as? [String], ids.allSatisfy({ lowerUUID($0) != nil }) else { throw failure }
                wire["predecessor_task_ids"] = ids
            }
        }
        if type == "filemeta" { try copyIDs(["folder_id"]) }
        if type == "filemeta" || type == "doc" { try copyIDs(["storage_object_id"]) }
        if let mentions = input["mentions"] as? [[String:Any]], !mentions.isEmpty {
            wire["mentions"] = try mentions.map { mention -> [String:String] in
                guard let npub = mention["npub"] as? String, NostrKeys.isValidNpub(npub),
                      let kind = mention["type"] as? String, ["agent","human","user","person"].contains(kind) else { throw failure }
                return ["npub":npub,"type":kind]
            }
        }
        for key in [field,"description","metadata","mime","size"] where input[key] != nil { plain[key] = input[key] }
        guard plain[field] is String else { throw failure }
        let sync = SyncEncryption.shared
        guard let state = await sync.state(scope), !state.rotationRequired, let epoch = state.epoch,
              await sync.keyring.hasKey(epoch: epoch, scope: scope) else {
            await sync.forceReprobe(scope)
            throw SyncEncryptionError.checking
        }
        let envelope = try await sync.keyring.seal(rawJSON(plain), type: type, context: parent + ":" + id, scope: scope)
        guard envelope.epoch == epoch else { throw SyncEncryptionError.checking }
        if create { wire["id"] = id }
        wire["enc"] = envelope.object
        return try rawJSON(wire)
    }
}

extension SyncEncryption {
    func openTyped(_ row: [String:Any], scope: WorkspaceKeyScope) async throws -> [String:Any]? {
        var metadata = row["metadata"] as? [String:Any] ?? [:]
        let invalid = SyncEncryptionError.malformedEnvelope
        if let first = row["sync_enc"], let second = metadata["sync_enc"] {
            guard try SyncEnvelope(json: first) == SyncEnvelope(json: second) else { throw invalid }
        }
        guard let sealed = metadata.removeValue(forKey: "sync_enc") ?? row["sync_enc"] else {
            guard row["id"] != nil else { return nil }
            // A thread implicitly allocated by a message has no separately sealed title.
            if row["source_message_id"] is String, row["title"] as? String == "[encrypted]", row["body"] == nil {
                var untitled = row
                untitled["title"] = NSNull()
                return untitled
            }
            if ["body","emoji","display_name","title"].contains(where: { row[$0] as? String == "[encrypted]" }) { throw invalid }
            if row["workspace_id"] != nil, row["channel_id"] != nil, row["record_state"] as? String != "deleted" {
                let commentOrMessage = row["body"] is String && ["task_id","file_id","doc_id","sender_npub","thread_id"].contains { row[$0] != nil }
                let taskOrDoc = row["title"] is String && (row["priority"] != nil || row["storage_object_id"] != nil || row["parent_folder_id"] != nil)
                if commentOrMessage || taskOrDoc || (row["emoji"] != nil && row["target_id"] != nil) ||
                   (row["display_name"] != nil && row["storage_object_id"] != nil) { throw invalid }
            }
            return nil
        }
        guard let id = lowerUUID(row["id"] as? String), row["workspace_id"] == nil || row["workspace_id"] as? String == scope.workspaceId else { throw invalid }
        var parent = lowerUUID(row["channel_id"] as? String)
        let type: String, field: String
        if row["emoji"] != nil {
            parent = lowerUUID(row["target_id"] as? String); type = "reaction"; field = "emoji"
        } else if row["body"] != nil {
            if let owner = ["task_id","doc_id","file_id"].compactMap({ lowerUUID(row[$0] as? String) }).first {
                parent = owner; type = "comment"
            } else { type = "message" }
            field = "body"
        } else if row["display_name"] != nil { type = "filemeta"; field = "display_name" }
        else {
            field = "title"
            if row["priority"] != nil || row["state"] != nil { type = "task" }
            else if row["storage_object_id"] != nil { type = "doc" }
            else if row["source_message_id"] != nil { type = "thread" }
            else if row["parent_folder_id"] != nil { type = "folder" }
            else { throw invalid }
        }
        guard let parent, row[field] as? String == "[encrypted]" else { throw invalid }
        let envelope = try SyncEnvelope(json: sealed)
        let bytes = try await keyring.open(envelope, type: type, context: parent + ":" + id, scope: scope)
        guard let plain = try JSONSerialization.jsonObject(with: bytes) as? [String:Any],
              plain["v"] as? Int == 1, let text = plain[field] as? String else { throw invalid }
        var result = row
        result["sync_enc"] = nil
        result[field] = text
        if type == "comment", row["file_id"] != nil {
            for key in ["anchor","file_version_id","client_request_id"] where plain[key] != nil { result[key] = plain[key] }
        }
        if type == "reaction" { result["emoji_shortcode"] = text }
        if type == "filemeta" {
            // A storage SHA identifies ciphertext. Use the readable file's revision for
            // cache lookup and authenticate bytes against the storage ID on download.
            var version = result["current_version"] as? [String:Any] ?? [:]
            version["sha256_hex"] = nil
            version["size_bytes"] = nil
            result["current_version"] = version
            if var object = result["object"] as? [String:Any], var storage = object["storage_object"] as? [String:Any] {
                storage["sha256_hex"] = nil
                storage["size_bytes"] = nil
                object["storage_object"] = storage
                result["object"] = object
            }
        }
        if let extra = plain["metadata"] as? [String:Any] {
            for (key,value) in extra where key != "comment_status" && key != "sync_enc" {
                if ["parent_task_id","predecessor_task_ids"].contains(key), metadata[key] != nil { continue }
                metadata[key] = value
            }
        }
        result["metadata"] = metadata
        if type == "task" || type == "filemeta" { result["description"] = plain["description"] }
        if let mime = plain["mime"] as? String { result["content_type"] = mime }
        if let size = plain["size"] as? Int { result["size_bytes"] = size }
        return result
    }
}
