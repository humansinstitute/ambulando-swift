import Foundation
import Testing
@testable import AmbulandoLocalAgent

struct DocUpdateTests {
    @Test(arguments: [false, true]) func signedDocumentUpdate(legacy: Bool) throws {
        let workspace = HostLaunchBridgeTests.workspace
        let origin = HostLaunchBridgeTests.origin
        let doc = HostLaunchBridgeTests.thread
        let object = UUID().uuidString.lowercased()
        let identity = try LocalAgentIdentity.loadOrCreate(secretStore: InMemorySecretStore(), account: "test")
        var policy = AgentSigningPolicy(allowedNStackOrigins: [origin], allowedWorkspaces: [workspace])
        policy.allowsCLIReadRoutes = true
        let context = HostBridgeContext(origin: origin, workspace_id: workspace, app_npub: HostLaunchBridgeTests.app,
                                        scope_id: workspace, channel_id: doc, job_id: "test", job_kind: "chat")
        let session = HostLaunchBridge.Session(context: context, agentId: "test", agentNpub: identity.npub,
                                               sign: .init(identity: identity, policy: policy), authorized: { true })
        let version = legacy ? object : doc + ":17"
        let input: DocumentUpdate.JSON = ["workspace_id": workspace, "doc_id": doc, "row_version": 17,
                                         "body": "sample", "base_version_id": version, "base_body_sha256_hex": SHA256Hex.of("old")]
        let base = "/api/v4/flightdeck-pg/workspaces/" + workspace
        let record: DocumentUpdate.JSON = ["id": doc, "workspace_id": workspace, "scope_id": workspace,
                                           "channel_id": doc, "row_version": 17]
        let canonical: DocumentUpdate.JSON = ["row_version": 17, "version_id": version, "body_sha256_hex": SHA256Hex.of("old")]
        var routes = [String]()
        let result = DocumentUpdate.run(input, session: session, valid: { true }) { req in
            let path = try #require(req.url?.path)
            routes.append((req.httpMethod ?? "") + " " + path)
            #expect(req.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Nostr ") == true)
            var response: DocumentUpdate.JSON = [:]
            if path.hasSuffix("/body") { response = ["doc": record, "canonical_version": canonical] }
            if path.hasSuffix("/prepare") { response["object_id"] = object }
            if path.hasSuffix("/acquire") { response["lease"] = ["lease_token": "lease"] }
            if req.httpMethod == "PATCH" {
                let bytes = try #require(req.httpBody)
                let patch = try JSONSerialization.jsonObject(with: bytes) as? DocumentUpdate.JSON
                #expect(patch?["lease_token"] as? String == "lease")
                #expect(patch?["storage_object_id"] as? String == object)
                #expect(patch?["base_version_id"] as? String == version)
                #expect(patch?["row_version"] as? Int == 17)
                #expect(patch?["base_body_sha256_hex"] as? String == SHA256Hex.of("old"))
            }
            return try JSONSerialization.data(withJSONObject: response)
        }
        #expect(result["ok"] as? Bool == true)
        #expect(routes == ["GET " + base + "/docs/" + doc + "/body", "POST " + base + "/storage/prepare", "PUT /api/v4/storage/" + object,
                           "POST /api/v4/storage/" + object + "/complete", "GET " + base + "/edit-leases",
                           "POST " + base + "/edit-leases/acquire", "PATCH " + base + "/docs/" + doc])
        for (key, bad) in ["workspace_id": doc, "doc_id": doc + "/other", "storage_object_id": object,
                           "lease_token": "caller"] {
            var malicious = input
            malicious[key] = bad
            let denied = DocumentUpdate.run(malicious, session: session, valid: { true }) { _ in
                Issue.record("unexpected request")
                return Data()
            }
            #expect(denied["ok"] as? Bool == false)
        }
        for bad in [doc + ":16", object + ":17", doc + ":017", object] {
            var request = input
            request["base_version_id"] = bad
            var snapshot = canonical
            // Even matching composite IDs must belong to this document and row.
            if bad.contains(":") { snapshot["version_id"] = bad }
            else { snapshot["version_id"] = doc + ":17" }
            let denied = DocumentUpdate.run(request, session: session, valid: { true }) { req in
                #expect(req.httpMethod == "GET")
                return try JSONSerialization.data(withJSONObject: ["doc": record, "canonical_version": snapshot])
            }
            #expect(denied["ok"] as? Bool == false)
        }
        for key in ["scope_id", "channel_id", "row_version", "body_sha256_hex"] {
            var stale = record
            var baseVersion = canonical
            if key == "body_sha256_hex" { baseVersion[key] = SHA256Hex.of("changed") }
            else { stale[key] = "changed" }
            let denied = DocumentUpdate.run(input, session: session, valid: { true }) { req in
                #expect(req.httpMethod == "GET")
                return try JSONSerialization.data(withJSONObject: ["doc": stale, "canonical_version": baseVersion])
            }
            #expect(denied["ok"] as? Bool == false)
        }
        #expect(throws: LocalAgentError.self) {
            try policy.verifyNStackRequest(url: URL(string: origin + base + "/docs/" + doc)!, method: "PATCH")
        }
    }
}

extension DocUpdateTests {
    @Test(arguments: ["chat", "routine"], ["document", "file", "html"])
    func signedCreation(job: String, kind: String) throws {
        let workspace = HostLaunchBridgeTests.workspace
        let origin = HostLaunchBridgeTests.origin
        let channel = HostLaunchBridgeTests.thread
        let object = UUID().uuidString.lowercased()
        let identity = try LocalAgentIdentity.loadOrCreate(secretStore: InMemorySecretStore(), account: "test")
        let policy = AgentSigningPolicy.jobBridge(origin: origin, workspace: workspace)
        let context = HostBridgeContext(origin: origin, workspace_id: workspace, app_npub: HostLaunchBridgeTests.app,
                                        scope_id: workspace, channel_id: channel, job_id: "test", job_kind: job)
        let session = HostLaunchBridge.Session(context: context, agentId: "test", agentNpub: identity.npub,
                                               sign: .init(identity: identity, policy: policy), authorized: { true })
        let doc = kind == "document"
        let mime = doc ? "application/vnd.wingman.flightdeck.document-content+json" : "text/html"
        let body = doc ? #"{"format":"document_content_v1","content_model":{"content":"Hello"}}"# : "<p>Hello</p>"
        let input: DocumentUpdate.JSON = ["op": "content_create", "workspace_id": workspace, "channel_id": channel,
            "kind": kind, "title": "Test", "content_type": mime, "base64_data": Data(body.utf8).base64EncodedString()]
        var paths = [String]()
        let result = DocumentUpdate.run(input, session: session, valid: { true }) { request in
            let path = try #require(request.url?.path)
            paths.append(path)
            #expect(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Nostr ") == true)
            if path.hasSuffix("/prepare") { return try JSONSerialization.data(withJSONObject: ["object_id": object]) }
            if path.contains("/channels/") {
                let bytes = try #require(request.httpBody)
                let record = try #require(JSONSerialization.jsonObject(with: bytes) as? DocumentUpdate.JSON)
                #expect(record["storage_object_id"] as? String == object)
                #expect((record["metadata"] != nil) == (kind == "html"))
            }
            return Data("{}".utf8)
        }
        let base = "/api/v4/flightdeck-pg/workspaces/" + workspace
        let storage = "/api/v4/storage/" + object
        #expect(paths == [base + "/storage/prepare", storage, storage + "/complete",
                          base + "/channels/" + channel + (doc ? "/docs" : "/files")])
        #expect(result["ok"] as? Bool == true)
        for key in ["workspace_id", "channel_id", "storage_object_id"] {
            var bad = input
            bad[key] = object
            let denied = DocumentUpdate.run(bad, session: session, valid: { true }) { _ in
                Issue.record("Unexpected request")
                return Data()
            }
            #expect(denied["ok"] as? Bool == false)
        }
    }
}
