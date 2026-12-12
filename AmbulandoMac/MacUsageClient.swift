import AmbulandoCore
import Foundation

struct MacUsageClient: Sendable {
    let signer: any EventSigner
    let owner: String
    let transport: any HTTPTransport

    func page(before: String?) async throws -> MacUsageReport {
        guard let key = NostrKeys.publicKeyHex(npub: owner),
              try await signer.publicKeyHex() == key else { throw IdentityError.locked }
        var query = [URLQueryItem(name: "limit", value: "25")]
        if let before { query.append(URLQueryItem(name: "before", value: before)) }
        let url = try TowerOrigin(ManagedRelayPayerClient.origin).url
            .appending(path: "v1/account/usage").appending(queryItems: query)
        let tags = NIP98.tags(url: url, method: "GET", body: nil)
            + [["nonce", UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()]]
        let event = try await signer.sign(.init(kind: NIP98.kind, tags: tags, content: ""))
        guard event.pubkey == key else { throw IdentityError.locked }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Nostr " + (try JSONEncoder().encode(event)).base64EncodedString(),
                         forHTTPHeaderField: "Authorization")
        try Task.checkCancellation()
        let (data, response) = try await transport.send(request)
        guard response.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try MacUsageReport.decode(data, owner: owner)
    }
}
