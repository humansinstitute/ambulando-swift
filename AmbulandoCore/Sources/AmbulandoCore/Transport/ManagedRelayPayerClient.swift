import Foundation

/// The two payer operations used by native preview setup. The Tower API allowlist is independent.
public struct ManagedRelayPayerClient: Sendable {
    public static let origin = "https://ambulando-ai.a.otherstuff.ai"

    let signer: any EventSigner
    let expectedNpub: String
    let transport: any HTTPTransport

    public init(signer: any EventSigner, expectedNpub: String, transport: any HTTPTransport = URLSessionTransport()) {
        self.signer = signer
        self.expectedNpub = expectedNpub
        self.transport = transport
    }

    public func account(origin: String) async throws -> Data {
        try await request(origin: origin, grantBody: nil)
    }

    public func createGrant(origin: String, body: Data) async throws -> Data {
        try await request(origin: origin, grantBody: body)
    }

    private func request(origin: String, grantBody: Data?) async throws -> Data {
        let relay = try TowerOrigin(origin)
        guard relay.url.scheme == "https", relay.description == Self.origin else {
            throw TowerError.unsafeOrigin
        }
        let method = grantBody == nil ? "GET" : "POST"
        let url = relay.url.appending(path: grantBody == nil ? "v1/account" : "v1/grants")
        let tags = NIP98.tags(url: url, method: method, body: grantBody)
            + [["nonce", UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()]]
        guard let expectedHex = NostrKeys.publicKeyHex(npub: expectedNpub),
              try await signer.publicKeyHex() == expectedHex else { throw IdentityError.locked }
        let event = try await signer.sign(.init(kind: NIP98.kind, tags: tags, content: ""))
        guard event.pubkey == expectedHex else { throw IdentityError.locked }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = grantBody
        request.setValue("Nostr " + (try JSONEncoder().encode(event)).base64EncodedString(), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if grantBody != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            let failure = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let code = failure?["code"] as? String ?? failure?["error"] as? String ?? "request_failed"
            throw ManagedRelayRequestError(status: response.statusCode, code: code)
        }
        return data
    }
}

private struct ManagedRelayRequestError: LocalizedError {
    let status: Int
    let code: String

    var errorDescription: String? { "Managed Tinfoil returned HTTP \(status) (\(code.prefix(80)))." }
}
