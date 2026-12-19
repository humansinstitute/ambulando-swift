import WebKit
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

@MainActor final class PrivateFetch: NSObject, WKScriptMessageHandlerWithReply {
    weak var viewer: PrivateSiteViewer?
    private let gate = TransferGate()
    #if DEBUG && AMBULANDO_TEST
    let deployment = DisposableDeployment()
    #endif
    private var active = 0
    func revoke() { viewer = nil; gate.stop() }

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
        #if DEBUG && AMBULANDO_TEST
        if PrivateSiteFixture.enabled {
            return deployment.reply(url, method, headers, data) ?? denied
        }
        #endif
        active += 1
        defer { active -= 1 }
        let request = APIRequest(url: url, method: method, headers: headers, data: data)
        guard let (status, bytes, fields) = await Task.detached(priority: .utility, operation: { [gate] in request.send(gate) }).value,
              viewer === host, host.valid() else { return denied }
        return (["status":status, "data":bytes.base64EncodedString(), "headers":fields], nil)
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
