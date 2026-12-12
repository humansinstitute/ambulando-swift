// Run with scripts/check-mac-usage.sh after a Mac Debug build.
import AmbulandoCore
import Foundation

private struct Signer: EventSigner {
    let key: String
    let changed: Bool
    func publicKeyHex() async throws -> String { key }
    func sign(_ template: NostrEventTemplate) async throws -> NostrEvent {
        NostrEvent(id: "", pubkey: changed ? "" : key, created_at: template.createdAt,
                   kind: template.kind, tags: template.tags, content: template.content, sig: "")
    }
}

private actor Capture: HTTPTransport {
    private var nonces = Set<String>()
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        precondition(url.absoluteString == ManagedRelayPayerClient.origin + "/v1/account/usage?limit=25&before=99")
        precondition(request.httpMethod == "GET" && request.httpBody == nil && !request.httpShouldHandleCookies)
        let auth = request.value(forHTTPHeaderField: "Authorization")!
        precondition(auth.hasPrefix("Nostr "))
        let event = try JSONDecoder().decode(NostrEvent.self, from: Data(base64Encoded: String(auth.dropFirst(6)))!)
        precondition(event.kind == 27235 && event.content.isEmpty)
        precondition(event.tags[0] == ["u", url.absoluteString] && event.tags[1] == ["method", "GET"])
        precondition(event.tags[2][0] == "nonce" && nonces.insert(event.tags[2][1]).inserted)
        let owner = NostrKeys.npub(publicKeyHex: event.pubkey)!
        let json = """
        {"owner":{"kind":"person","npub":"\(owner)"},"trial":"0","available":"0","held":"0",
        "monthly":"0","purchased":"0","adopted":"0","debt":"0","daily":[],"monthly_spend":[],
        "agents":[],"models":[],"history":[],"next_before":null}
        """
        return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

@main
struct RequestCheck {
    static func main() async throws {
        let key = String(repeating: "a", count: 64)
        let owner = NostrKeys.npub(publicKeyHex: key)!
        let capture = Capture()
        let signer = Signer(key: key, changed: false)
        let client = MacUsageClient(signer: signer, owner: owner, transport: capture)
        for _ in 0..<2 { _ = try await client.page(before: "99") }
        for wrong in [Signer(key: "", changed: false), Signer(key: key, changed: true)] {
            do {
                _ = try await MacUsageClient(signer: wrong, owner: owner, transport: capture).page(before: "99")
                fatalError("Wrong signer accepted")
            } catch IdentityError.locked {}
        }
        print("PASS exact GET, signed query, fresh nonce, mismatched and changed signer")
    }
}
