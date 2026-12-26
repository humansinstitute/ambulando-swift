import RoutineStorage
import Foundation
import Synchronization

/// A private, single-request grant. Neither a caller-selected URL nor a storage ID
/// can enter the signing policy. The bridge returns only the final publication response.
struct DocumentUpdate: Sendable {
    let workspace: String
    private let target: URL
    private let method: String
    private let digest: String?

    private init(workspace: String, target: URL, method: String, digest: String?) {
        self.workspace = workspace
        self.target = target
        self.method = method
        self.digest = digest
    }

    func matches(_ url: URL, _ verb: String, _ hash: String?) -> Bool {
        url.absoluteString == target.absoluteString && verb == method && hash == digest
    }

    typealias JSON = [String: Any]
    enum Failure: Error { case denied, http(Int) }

    static func run(_ input: JSON, session: HostLaunchBridge.Session,
                    valid: () -> Bool, send: (URLRequest) throws -> Data = exchange) -> JSON {
        guard let signer = session.noteSigner, signer.policy.allowsCLIReadRoutes,
              let workspace = session.context.workspace_id, workspace.utf8.count == 36, isLowercaseUUID(workspace),
              input["workspace_id"] as? String == workspace,
              let raw = session.context.origin, let bound = URL(string: raw),
              let origin = try? AgentSigningPolicy.normalizedOrigin(bound),
              let scope = session.context.scope_id, let channel = session.context.channel_id,
              let app = session.context.app_npub, NostrKeys.isValidNpub(app),
              isLowercaseUUID(channel)
        else { return HostLaunchBridge.failure("operation_denied", "Invalid workspace binding.") }

        func call(_ method: String, _ path: String, _ payload: JSON? = nil) throws -> JSON {
            guard valid(), let url = URL(string: origin + path) else { throw Failure.denied }
            let data = try payload.map { try JSONSerialization.data(withJSONObject: $0) }
            var policy = signer.policy
            policy.documentRequest = Self(workspace: workspace, target: url, method: method, digest: data.map(SHA256Hex.of))
            let header = try signer.identity.nstackAuthorization(url: url, method: method, body: data,
                                                                policy: policy, includeNonce: false)
            var request = URLRequest(url: url, timeoutInterval: 12)
            request.httpMethod = method
            request.httpBody = data
            request.setValue(header, forHTTPHeaderField: "Authorization")
            request.setValue(app, forHTTPHeaderField: "x-flightdeck-pg-app-npub")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if data != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            let bytes = try send(request)
            guard valid() else { throw Failure.denied }
            if bytes.isEmpty { return [:] }
            guard let result = try JSONSerialization.jsonObject(with: bytes) as? JSON else { throw Failure.denied }
            return result
        }

        let base = "/api/v4/flightdeck-pg/workspaces/\(workspace)"
        func upload(_ bytes: Data, name: String, mime: String) throws -> String {
            let prepared = try call("POST", base + "/storage/prepare", [
                "file_name": name, "size_bytes": bytes.count, "content_type": mime])
            guard let object = prepared["object_id"] as? String, object.utf8.count == 36,
                  isLowercaseUUID(object) else { throw Failure.denied }
            let storage = "/api/v4/storage/" + object
            _ = try call("PUT", storage, ["base64_data": bytes.base64EncodedString()])
            _ = try call("POST", storage + "/complete", ["size_bytes": bytes.count, "sha256_hex": SHA256Hex.of(bytes)])
            return object
        }

        if input["op"] as? String == "content_create" {
            guard input["channel_id"] as? String == channel,
                  let kind = input["kind"] as? String, ["document", "file", "html"].contains(kind),
                  let title = input["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let mime = input["content_type"] as? String, !mime.isEmpty,
                  let encoded = input["base64_data"] as? String, let bytes = Data(base64Encoded: encoded),
                  Set(input.keys).isSubset(of: ["v","session","op","workspace_id","channel_id","kind",
                                                "title","content_type","base64_data","summary","description","folder_id"])
            else { return HostLaunchBridge.failure("operation_denied", "Invalid channel content.") }
            do {
                let document = kind == "document"
                var record: JSON = [document ? "title" : "display_name": title]
                if document {
                    guard mime == "application/vnd.wingman.flightdeck.document-content+json",
                          let body = try JSONSerialization.jsonObject(with: bytes) as? JSON,
                          body["format"] as? String == "document_content_v1",
                          body["content_model"] is JSON else { throw Failure.denied }
                    record["summary"] = input["summary"] as? String
                } else if kind == "html" {
                    guard mime == "text/html", String(data: bytes, encoding: .utf8) != nil else { throw Failure.denied }
                    let artefact: JSON = ["schema_version": 1, "type": "html", "format_version": 1, "editor_id": "builtin.html"]
                    record["metadata"] = ["html_artifact": true, "artefact": artefact] as JSON
                } else {
                    record["description"] = input["description"] as? String
                    if let folder = input["folder_id"] {
                        guard let id = folder as? String, isLowercaseUUID(id) else { throw Failure.denied }
                        record["folder_id"] = id
                    }
                }
                record["storage_object_id"] = try upload(bytes, name: document ? "document.document.json" : title, mime: mime)
                let result = try call("POST", base + "/channels/" + channel + (document ? "/docs" : "/files"), record)
                return ["v": HostLaunchBridge.version, "ok": true, "result": result]
            } catch Failure.http(let status) {
                return HostLaunchBridge.failure("content_create_failed", "Publication returned HTTP \(status).")
            } catch {
                return HostLaunchBridge.failure("content_create_failed", "Publication could not be confirmed.")
            }
        }
        guard let doc = input["doc_id"] as? String, doc.utf8.count == 36, isLowercaseUUID(doc),
              let version = input["row_version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(),
              let row = Int(version.stringValue), row > 0,
              Set(input.keys).isSubset(of: ["v","session","op","workspace_id","doc_id","row_version",
                                             "title","summary","body","base_version_id","base_body_sha256_hex"])
        else { return HostLaunchBridge.failure("operation_denied", "Invalid document or workspace binding.") }
        do {
            var patch: JSON = ["row_version": row]
            for field in ["title", "summary"] where input[field] != nil {
                guard let text = input[field] as? String else { throw Failure.denied }
                patch[field] = text
            }
            let editingBody = input["body"] != nil
            let snapshot = try call("GET", base + "/docs/" + doc + (editingBody ? "/body" : ""))
            guard let record = snapshot["doc"] as? JSON, record["id"] as? String == doc,
                  record["workspace_id"] as? String == workspace, record["scope_id"] as? String == scope,
                  record["channel_id"] as? String == channel else { throw Failure.denied }
            guard record["row_version"] as? Int == row else { throw Failure.http(409) }
            if editingBody {
                guard let body = input["body"] as? String,
                      let id = input["base_version_id"] as? String, id == "\(doc):\(row)" || (id.utf8.count == 36 && isLowercaseUUID(id)),
                      let hash = input["base_body_sha256_hex"] as? String, hash.utf8.count == 64,
                      hash.allSatisfy({ $0.isHexDigit }) else { throw Failure.denied }
                guard let canonical = snapshot["canonical_version"] as? JSON,
                      canonical["row_version"] as? Int == row, canonical["version_id"] as? String == id,
                      (canonical["body_sha256_hex"] as? String)?.lowercased() == hash.lowercased()
                else { throw Failure.http(409) }
                let model: JSON = ["content": body, "content_format": NSNull(), "content_blocks": []]
                let bytes = try JSONSerialization.data(withJSONObject: ["format": "document_content_v1", "content_model": model])
                patch["storage_object_id"] = try upload(bytes, name: doc + ".document.json",
                    mime: "application/vnd.wingman.flightdeck.document-content+json")
                patch["base_version_id"] = id
                patch["base_body_sha256_hex"] = hash
            }
            guard patch.count > 1 else { throw Failure.denied }
            let leases = base + "/edit-leases"
            let inspection = try call("GET", leases + "?entity_type=document&entity_id=" + doc)
            let proto = "document_concurrent_edit_v1"
            var acquire: JSON = ["entity_type": "document", "entity_id": doc, "ttl_seconds": 120]
            if (inspection["document_edit_protocols"] as? [String])?.contains(proto) == true {
                acquire["document_edit_protocol"] = proto
                acquire["editor_session_id"] = UUID().uuidString.lowercased()
            }
            let result = try call("POST", leases + "/acquire", acquire)
            guard let lease = result["lease"] as? JSON, let token = lease["lease_token"] as? String, !token.isEmpty
            else { throw Failure.denied }
            if let editor = acquire["editor_session_id"] as? String {
                guard result["document_edit_protocol"] as? String == proto,
                      lease["editor_session_id"] as? String == editor else { throw Failure.denied }
            }
            patch["lease_token"] = token
            let updated = try call("PATCH", base + "/docs/" + doc, patch)
            return ["v": HostLaunchBridge.version, "ok": true, "result": updated]
        } catch Failure.http(let status) {
            return HostLaunchBridge.failure(status == 409 ? "conflict" : "document_update_failed", "Document update returned HTTP \(status).")
        } catch {
            return HostLaunchBridge.failure("document_update_failed", "Document update could not be confirmed.")
        }
    }

    // Runs on the bridge's bounded socket worker.
    static func exchange(_ request: URLRequest) throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 12
        let session = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let done = DispatchSemaphore(value: 0)
        let result = Mutex<Result<Data, Failure>>(.failure(.denied))
        session.dataTask(with: request) { data, response, error in
            defer { done.signal() }
            guard error == nil, let status = (response as? HTTPURLResponse)?.statusCode else { return }
            result.withLock { $0 = (200..<300).contains(status) ? .success(data ?? Data()) : .failure(.http(status)) }
        }.resume()
        guard done.wait(timeout: .now() + 14) == .success else { throw Failure.denied }
        return try result.withLock { try $0.get() }
    }
}

extension DocumentUpdate {
    /// The job supplies no URL, account, namespace, row owner or channel.
    static func quickData(_ input: JSON, session: HostLaunchBridge.Session,
                          valid: @escaping @Sendable () -> Bool) throws -> (QuickDataBridge, String) {
        guard Set(input.keys).isSubset(of: ["v","session","op","workspace_id","channel_id","artefact_id","body_base64"]),
              let signer = session.noteSigner, signer.policy.allowsCLIReadRoutes,
              let workspace = session.context.workspace_id, isLowercaseUUID(workspace),
              let channel = session.context.channel_id, isLowercaseUUID(channel),
              input["workspace_id"] == nil || input["workspace_id"] as? String == workspace,
              input["channel_id"] == nil || input["channel_id"] as? String == channel,
              let origin = session.context.origin.flatMap(URL.init(string:)),
              let app = session.context.app_npub, NostrKeys.isValidNpub(app),
              let file = input["artefact_id"] as? String, isLowercaseUUID(file),
              let encoded = input["body_base64"] as? String, encoded.utf8.count <= 87384,
              let bytes = Data(base64Encoded: encoded), bytes.count <= 65536,
              let body = String(data: bytes, encoding: .utf8) else { throw Failure.denied }
        let host = try AgentSigningPolicy.normalizedOrigin(origin)
        let store = QuickDataStore(workspace: workspace, app: app, actorNpub: session.agentNpub,
                                   channel: channel, file: file, revision: nil) { method, path, data in
            guard valid(), let url = URL(string: host + path) else { throw Failure.denied }
            var policy = signer.policy
            policy.documentRequest = Self(workspace: workspace, target: url, method: method, digest: data.map(SHA256Hex.of))
            var request = URLRequest(url: url, timeoutInterval: 12)
            request.httpMethod = method
            request.httpBody = data
            request.setValue(try signer.identity.nstackAuthorization(url: url, method: method, body: data,
                policy: policy, includeNonce: false), forHTTPHeaderField: "Authorization")
            if path.hasPrefix("/api/v5/") {
                request.setValue("11", forHTTPHeaderField: "x-nstack-app-data-manifest-version")
            } else {
                request.setValue(app, forHTTPHeaderField: "x-flightdeck-pg-app-npub")
            }
            if data != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            guard valid(), !Task.isCancelled else { throw Failure.denied }
            do { return try exchange(request) }
            catch Failure.http(409) { throw QuickDataBridge.Failure.conflict }
        }
        return (QuickDataBridge { try await store.execute($0) }, body)
    }
}
