import Foundation
import Synchronization

/// A single storage target derived from the bound origin and a fresh agent-authorized message.
struct VerifiedAttachment: Sendable {
    let workspace: String
    let contentURL: String

    private init(workspace: String, contentURL: String) {
        self.workspace = workspace
        self.contentURL = contentURL
    }

    static func check(raw: String, origin: String, workspace: String, app: String,
                      message: String, signer: HostLaunchBridge.Signer) throws -> Self? {
        let prefix = origin + "/api/v4/storage/"
        guard raw.hasPrefix(prefix), raw.hasSuffix("/content") else { return nil }
        let object = String(raw.dropFirst(prefix.count).dropLast("/content".count))
        guard signer.policy.allowsCLIReadRoutes, signer.policy.allowedWorkspaces == [workspace],
              isLowercaseUUID(workspace), isLowercaseUUID(message), isLowercaseUUID(object),
              NostrKeys.isValidNpub(app),
              workspace.utf8.count == 36, message.utf8.count == 36, object.utf8.count == 36,
              let source = URL(string: "\(origin)/api/v4/flightdeck-pg/workspaces/\(workspace)/messages/\(message)")
        else { return nil }

        var request = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        let header = try signer.identity.nstackAuthorization(url: source, method: "GET", body: nil, policy: signer.policy)
        request.setValue(header, forHTTPHeaderField: "Authorization")
        request.setValue(app, forHTTPHeaderField: "x-flightdeck-pg-app-npub")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let data = fetch(request),
              let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let row = envelope["message"] as? [String: Any],
              row["workspace_id"] as? String == workspace, row["id"] as? String == message,
              let attachments = row["attachments"] as? [[String: Any]],
              attachments.contains(where: { item in
                  let ids = ["storage_object_id", "storageObjectId", "object_id"].compactMap { item[$0] }
                  return !ids.isEmpty && ids.allSatisfy { $0 as? String == object }
              }) else { return nil }
        return Self(workspace: workspace, contentURL: raw)
    }

    // The socket server handles each peer on a bounded GCD worker, outside Swift's cooperative pool.
    private static func fetch(_ request: URLRequest) -> Data? {
        let done = DispatchSemaphore(value: 0)
        let result = Mutex<Data?>(nil)
        let task = Task.detached {
            defer { done.signal() }
            let config = URLSessionConfiguration.ephemeral
            config.urlCredentialStorage = nil
            config.httpCookieStorage = nil
            config.urlCache = nil
            config.timeoutIntervalForResource = 12
            let session = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url == request.url else { return }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 4 * 1024 * 1024 else { return }
                data.append(byte)
            }
            result.withLock { $0 = data }
        }
        guard done.wait(timeout: .now() + 13) == .success else {
            task.cancel()
            return nil
        }
        return result.withLock { $0 }
    }
}
