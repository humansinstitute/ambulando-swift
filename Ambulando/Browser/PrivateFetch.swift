import WebKit
#if os(macOS)
import PrivateHTTP

// Only the atomic cancellation flag is shared between the UI and transfers.
final class TransferGate: @unchecked Sendable {
    let pointer = site_gate()!
    func stop() { site_stop(pointer) }
    deinit { free(pointer) }
}

struct APIRequest: Sendable {
    let url: String
    let method: String
    let headers: [String: String]
    let data: Data

    func send(_ gate: TransferGate, limit: Int = 8388608) -> (Int, Data, [String:String])? {
        var list: UnsafeMutablePointer<curl_slist>?
        defer { curl_slist_free_all(list) }
        for (key, value) in headers {
            guard let next = curl_slist_append(list, key + ": " + value) else { return nil }
            list = next
        }
        var bytes = SiteBuffer(), fields = SiteBuffer()
        bytes.limit = limit
        fields.limit = limit
        defer { free(bytes.bytes); free(fields.bytes) }
        let status = data.withUnsafeBytes {
            site_request(gate.pointer, url, method, list, $0.baseAddress, $0.count, &bytes, &fields)
        }
        guard (200...599).contains(status), !(300...399).contains(status) || status == 304 else { return nil }
        var result: [String:String] = [:]
        if let raw = fields.bytes {
            for line in String(decoding: Data(bytes: raw, count: fields.size), as: UTF8.self).components(separatedBy: "\r\n") {
                let parts = line.split(separator: ":", maxSplits: 1)
                let key = parts.first?.lowercased() ?? ""
                if parts.count == 2 && !["set-cookie","set-cookie2"].contains(key) {
                    result[key] = parts[1].trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return (status, bytes.bytes.map { Data(bytes: $0, count: bytes.size) } ?? Data(), result)
    }
}

#else
import AmbulandoCore

private final class NoPrivateRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
#endif

@MainActor final class PrivateFetch: NSObject, WKScriptMessageHandlerWithReply {
    weak var viewer: PrivateSiteViewer?
    #if os(macOS)
    private let gate = TransferGate()
    #if DEBUG && AMBULANDO_TEST
    let deployment = DisposableDeployment()
    #endif

    func revoke() { viewer = nil; gate.stop() }

    #else
    var boundary: WorkspaceBoundary?
    var installation: NSiteInstallation?
    private var approvals: [NostrEvent] = []

    func approved(_ event: NostrEvent) {
        guard viewer?.valid() == true else { return }
        if approvals.count >= 12 { approvals.removeFirst() }
        approvals.append(event)
    }

    private func consume(_ authorization: String?, url: String, method: String, data: Data) -> Bool {
        guard let authorization, authorization.hasPrefix("Nostr "),
              let bytes = Data(base64Encoded: String(authorization.dropFirst(6))),
              let event = try? JSONDecoder().decode(NostrEvent.self, from: bytes),
              event.kind == 27235, event.content.isEmpty,
              NostrKeys.npub(publicKeyHex: event.pubkey) == boundary?.signerNpub,
              let index = approvals.firstIndex(of: event) else { return false }
        var tags = [["u", url], ["method", method]]
        if method == "POST" { tags.append(["payload", SHA256Hex.of(data)]) }
        guard event.tags == tags else { return false }
        approvals.remove(at: index)
        return true
    }
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config, delegate: NoPrivateRedirects(), delegateQueue: nil)
    }()

    func revoke() { viewer = nil; approvals.removeAll(); session.invalidateAndCancel() }

    private nonisolated static func send(_ request: URLRequest, using session: URLSession) async throws -> (Int, String) {
        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.url == request.url,
              !(300...399).contains(http.statusCode), http.expectedContentLength <= 8388608 else { throw URLError(.badServerResponse) }
        var bytes = Data()
        for try await byte in stream {
            guard bytes.count < 8388608 else { throw URLError(.dataLengthExceedsMaximum) }
            bytes.append(byte)
        }
        return (http.statusCode, bytes.base64EncodedString())
    }

    func allows(_ target: String, method: String) -> Bool {
        guard let boundary, let installation, let manifest = viewer?.manifest,
              let app = PrivateRowsPolicy.approvedApp(manifest, origin: boundary.origin, workspaceID: boundary.workspaceId,
                                         app: boundary.appNpub, fileID: installation.fileID,
                                         channel: installation.channelID, revision: installation.revision,
                                         digest: installation.sha256) else { return false }
        return PrivateRowsPolicy.allows(target, method: method, approvedApp: app)
    }
    #endif

    private var active = 0
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
        let denied: (Any?, String?) = (nil, "Private site request refused or unavailable")
        let frame = message.frameInfo
        guard let host = viewer, active < 6, host.valid(), frame.isMainFrame,
              host.web === message.webView, host.web.url == host.origin,
              frame.securityOrigin.protocol == "https", frame.securityOrigin.host == host.origin.host,
              let body = message.body as? [String:Any], let url = body["url"] as? String,
              host.manifest.permits(url), let method = body["method"] as? String,
              ["GET","HEAD","POST","PUT","PATCH","DELETE","OPTIONS"].contains(method),
              let headers = body["headers"] as? [String:String], headers.count <= 64,
              headers.allSatisfy({ key, value in
                  key.wholeMatch(of: /[a-z0-9-]{1,100}/) != nil &&
                  (["accept","authorization","content-type","if-match","if-none-match","range","cache-control","prefer"].contains(key) || key.hasPrefix("x-")) &&
                  value.utf8.count <= 16384 && value.utf8.allSatisfy { (32...126).contains($0) }
              }), let base64 = body["data"] as? String, base64.count <= 11_184_812,
              let data = Data(base64Encoded: base64), data.count <= 8_388_608,
              data.isEmpty || !["GET","HEAD"].contains(method) else { return denied }
        #if os(macOS) && DEBUG && AMBULANDO_TEST
        if PrivateSiteFixture.enabled {
            return deployment.reply(url, method, headers, data) ?? denied
        }
        #endif
        active += 1
        defer { active -= 1 }
        #if os(iOS)
        guard allows(url, method: method), let target = URL(string: url), let boundary,
              ["GET", "POST"].contains(method), consume(headers["authorization"], url: url, method: method, data: data),
              headers["x-flightdeck-pg-app-npub"] == boundary.appNpub,
              Set(headers.keys).isSubset(of: ["authorization","x-flightdeck-pg-app-npub","content-type","accept"]) else { return denied }
        var request = URLRequest(url: target)
        request.httpMethod = method
        request.allHTTPHeaderFields = headers
        request.httpShouldHandleCookies = false
        if method == "POST" { request.httpBody = data }
        guard let result = try? await Self.send(request, using: session), viewer === host, host.valid() else { return denied }
        return (["status": result.0, "data": result.1, "headers": ["content-type": "application/json"]], nil)
        #else
        let request = APIRequest(url: url, method: method, headers: headers, data: data)
        guard let (status, bytes, fields) = await Task.detached(priority: .utility, operation: { [gate] in request.send(gate) }).value,
              viewer === host, host.valid() else { return denied }
        return (["status":status, "data":bytes.base64EncodedString(), "headers":fields], nil)
        #endif
    }

    static let script = """
    window.fetch = async (input, init) => {
      const req = new Request(input, init);
      if (req.credentials === 'include') throw new TypeError('Credentials disabled');
      req.signal.throwIfAborted();
      const bytes = new Uint8Array(await req.arrayBuffer());
      let data = '';
      for(let i=0;i<bytes.length;i+=8192) data += String.fromCharCode(...bytes.subarray(i,i+8192));
      const reply = await window.webkit.messageHandlers.privateFetch.postMessage({
        url:req.url, method:req.method, headers:Object.fromEntries(req.headers), data:btoa(data)
      });
      req.signal.throwIfAborted();
      const body = req.method === 'HEAD' || [204,205,304].includes(reply.status) ? null :
        Uint8Array.from(atob(reply.data), x => x.charCodeAt(0));
      const response = new Response(body, reply);
      Object.defineProperty(response,'url',{value:req.url});
      return response;
    };
    """
}
