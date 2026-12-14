import Foundation

/// Payer operations used by native preview setup. The Tower API allowlist is independent.
public struct ManagedRelayPayerClient: Sendable {
    public static let origin = "https://ambulando-ai.a.otherstuff.ai"

    private static let catalogueTransport = URLSessionTransport(timeout: 12)

    /// Only active tariffs admit managed requests. This read needs neither a payer nor a grant.
    public static func activeModels(origin: String) async throws -> [String] {
        try await activeModels(origin: origin, transport: catalogueTransport)
    }

    static func activeModels(origin: String, transport: any HTTPTransport) async throws -> [String] {
        let relay = try TowerOrigin(origin)
        guard relay.description == Self.origin else { throw TowerError.unsafeOrigin }
        var request = URLRequest(url: relay.url.appending(path: "v1/tariffs"))
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport.send(request)
        guard response.statusCode == 200 else {
            throw ManagedRelayRequestError(status: response.statusCode, code: "model_list_unavailable")
        }
        struct Catalogue: Decodable {
            struct Tariff: Decodable { let model: String }
            let version: Int
            let tariffs: [Tariff]
        }
        let valid = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-/:")
        guard let catalogue = try? JSONDecoder().decode(Catalogue.self, from: data), catalogue.version == 1,
              catalogue.tariffs.allSatisfy({ !$0.model.isEmpty && $0.model.utf8.count <= 256 &&
                  $0.model.unicodeScalars.allSatisfy(valid.contains) }) else {
            throw TowerError.malformed("managed model list")
        }
        return Set(catalogue.tariffs.map(\.model)).sorted()
    }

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

    public func grants(origin: String) async throws -> Data {
        try await request(origin: origin, grantBody: nil, listing: true)
    }

    /// Compensate only a new issuance whose postcondition could not be verified.
    public func revokeGrant(origin: String, id: UUID) async throws {
        _ = try await request(origin: origin, grantBody: nil, revoke: id)
    }

    private func request(origin: String, grantBody: Data?, listing: Bool = false, revoke: UUID? = nil) async throws -> Data {
        let relay = try TowerOrigin(origin)
        guard relay.url.scheme == "https", relay.description == Self.origin else {
            throw TowerError.unsafeOrigin
        }
        let method: String
        let url: URL
        if let revoke {
            method = "DELETE"
            url = relay.url.appending(path: "v1/grants/" + revoke.uuidString.lowercased())
        } else {
            method = grantBody == nil ? "GET" : "POST"
            url = relay.url.appending(path: !listing && grantBody == nil ? "v1/account" : "v1/grants")
        }
        let tags = NIP98.tags(url: url, method: method, body: grantBody)
            + [["nonce", UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()]]
        guard let expectedHex = NostrKeys.publicKeyHex(npub: expectedNpub),
              try await signer.publicKeyHex() == expectedHex else { throw IdentityError.locked }
        let event = try await signer.sign(.init(kind: NIP98.kind, tags: tags, content: ""))
        guard event.pubkey == expectedHex else { throw IdentityError.locked }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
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
