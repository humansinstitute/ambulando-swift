import Foundation
import Darwin

/// Signed public backend locator. It conveys no workspace, membership or app approval.
public struct InstanceConnection: Decodable, Sendable, Equatable {
    public let type: String
    public let version: Int
    public let service_npub: String
    public let transports: WorkspaceConnection.Transports
    public let policy: WorkspaceConnection.Policy
    public static let prefix = "nstack:instance:v1:"
    public var modes: [String] { (transports.fips == nil ? [] : ["fips"]) + (transports.https == nil ? [] : ["https"]) }

    public func origin(mode: String) throws -> TowerOrigin {
        guard modes.contains(mode) else { throw TowerError.descriptor("unsupported instance transport") }
        if mode == "fips", let f = transports.fips {
            return try TowerOrigin("http://\(f.host)" + (f.port == 80 ? "" : ":\(f.port)"))
        }
        return try TowerOrigin(transports.https!.url)
    }

    public static func parse(_ code: String, now: Int = Int(Date().timeIntervalSince1970)) throws -> Self {
        guard code.utf8.count <= 2200, code.hasPrefix(prefix) else { throw TowerError.descriptor("unsupported instance code or size") }
        let encoded = String(code.dropFirst(prefix.count))
        guard encoded.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else { throw TowerError.descriptor("invalid instance encoding") }
        let base = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let data = Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4)),
              data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") == encoded else { throw TowerError.descriptor("noncanonical instance encoding") }
        _ = try CanonicalConnectionJSON.object(data)
        let event = try JSONDecoder().decode(NostrEvent.self, from: data)
        _ = try WorkspaceConnection.signed(event, kind: 30383, tag: "nstack-instance-connection-v1", now: now)
        let value = try JSONDecoder().decode(Self.self, from: Data(event.content.utf8))
        guard value.type == "nstack-instance", value.version == 1,
              WorkspaceConnection.validNpub(value.service_npub), NostrKeys.npub(publicKeyHex: event.pubkey) == value.service_npub,
              !value.modes.isEmpty, value.policy.preferred == (value.transports.fips == nil ? "https" : "fips"), value.policy.fallback == "none" else { throw TowerError.descriptor("invalid instance identity or policy") }
        if let f = value.transports.fips {
            guard WorkspaceConnection.validNpub(f.peer_npub), f.host == f.peer_npub + ".fips", (1...65535).contains(f.port) else { throw TowerError.descriptor("FIPS peer/host mismatch") }
        }
        if let h = value.transports.https {
            guard h.url.hasPrefix("https://"), h.url.utf8.allSatisfy({ $0 < 128 }), Self.canonicalHTTPS(h.url), try TowerOrigin(h.url).description == h.url else { throw TowerError.descriptor("noncanonical HTTPS origin") }
        }
        // Reconstruct the frozen JS key order; equality also rejects unknown/null fields and number aliases.
        let q = NostrSerialization.quote
        var routes: [String] = []
        if let f = value.transports.fips { routes.append("\"fips\":{\"peer_npub\":\(q(f.peer_npub)),\"host\":\(q(f.host)),\"port\":\(f.port)}") }
        if let h = value.transports.https { routes.append("\"https\":{\"url\":\(q(h.url))}") }
        let content = "{\"type\":\"nstack-instance\",\"version\":1,\"service_npub\":\(q(value.service_npub)),\"transports\":{\(routes.joined(separator: ","))},\"policy\":{\"preferred\":\(q(value.policy.preferred)),\"fallback\":\"none\"}}"
        let wire = "{\"kind\":30383,\"created_at\":\(event.created_at),\"tags\":[[\"d\",\"nstack-instance-connection-v1\"]],\"content\":\(q(content)),\"pubkey\":\(q(event.pubkey)),\"id\":\(q(event.id)),\"sig\":\(q(event.sig))}"
        guard event.content == content, data == Data(wire.utf8) else { throw TowerError.descriptor("noncanonical instance JSON") }
        return value
    }

    private static func canonicalHTTPS(_ value: String) -> Bool {
        guard let c = URLComponents(string: value), let host = c.host, !host.isEmpty,
              c.port.map({ (0...65535).contains($0) }) ?? true else { return false }
        if host.hasPrefix("[") {
            var address = in6_addr()
            let input = String(host.dropFirst().dropLast())
            guard inet_pton(AF_INET6, input, &address) == 1 else { return false }
            let bytes = withUnsafeBytes(of: address) { Array($0) }
            let groups = stride(from: 0, to: 16, by: 2).map { UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]) }
            var bestStart = 0, bestCount = 0, at = 0
            while at < 8 {
                if groups[at] != 0 { at += 1; continue }
                let start = at
                while at < 8, groups[at] == 0 { at += 1 }
                if at - start > bestCount { bestStart = start; bestCount = at - start }
            }
            let text: String
            if bestCount >= 2 {
                text = groups[..<bestStart].map { String($0, radix: 16) }.joined(separator: ":") + "::" + groups[(bestStart + bestCount)...].map { String($0, radix: 16) }.joined(separator: ":")
            } else { text = groups.map { String($0, radix: 16) }.joined(separator: ":") }
            return host == "[" + text + "]"
        }
        // WHATWG URL normalizes numeric IPv4 aliases; only its dotted decimal output is canonical.
        let last = host.split(separator: ".").last.map(String.init) ?? ""
        if last.allSatisfy({ $0.isNumber }) || (last.lowercased().hasPrefix("0x") && last.dropFirst(2).allSatisfy({ $0.isHexDigit })) {
            let pieces = host.split(separator: ".", omittingEmptySubsequences: false)
            return pieces.count == 4 && pieces.allSatisfy { piece in
                guard let n = Int(piece), (0...255).contains(n) else { return false }
                return String(n) == piece
            }
        }
        return true
    }

    public func verifyProof(_ event: NostrEvent, nonce: String, url: String, now: Int = Int(Date().timeIntervalSince1970)) throws {
        let p = try WorkspaceConnection.signed(event, kind: 30384, tag: "nstack-connection-challenge-v1", now: now)
        try WorkspaceConnection.shape(p, ["nonce", "service_npub", "request_url", "expires_at"])
        struct Proof: Decodable { let nonce: String; let service_npub: String; let request_url: String; let expires_at: Int }
        let proof = try JSONDecoder().decode(Proof.self, from: Data(event.content.utf8))
        guard nonce.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil, proof.nonce == nonce, proof.request_url == url,
              proof.service_npub == service_npub, NostrKeys.npub(publicKeyHex: event.pubkey) == service_npub,
              event.created_at >= now - 60, event.created_at <= now + 5,
              proof.expires_at > now, proof.expires_at <= now + 60, proof.expires_at >= event.created_at else { throw TowerError.descriptor("instance proof mismatch or expired") }
    }

    /// Unsigned public challenge, on exactly one reviewed route. Production transports refuse redirects.
    public func prove(mode: String, transport: HTTPTransport) async throws -> TowerOrigin {
        let selected = try origin(mode: mode)
        let nonce = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).hex
        var components = URLComponents(url: selected.url, resolvingAgainstBaseURL: false)!
        components.path = "/api/v4/installation/identity-proof"
        components.queryItems = [URLQueryItem(name: "nonce", value: nonce)]
        guard let url = components.url else { throw TowerError.unsafePath }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport.send(request)
        try Task.checkCancellation()
        guard response.statusCode == 200, response.url == url, data.count <= 8192 else { throw TowerError.descriptor("instance proof request failed") }
        guard let body = try CanonicalConnectionJSON.object(data, canonical: false) as [String: Any]?, Set(body.keys) == ["proof"], let proof = body["proof"] as? [String: Any] else { throw TowerError.malformed("instance proof") }
        try WorkspaceConnection.shape(proof, ["kind", "created_at", "tags", "content", "pubkey", "id", "sig"])
        struct Response: Decodable { let proof: NostrEvent }
        let event = try JSONDecoder().decode(Response.self, from: data).proof
        try await Task.detached { try self.verifyProof(event, nonce: nonce, url: url.absoluteString) }.value
        return selected
    }
}
