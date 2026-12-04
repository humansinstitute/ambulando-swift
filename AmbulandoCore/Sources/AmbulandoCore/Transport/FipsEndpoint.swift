import Foundation
import CryptoKit

/// FIPS v0.5 peer addressing: fd || SHA256(raw x-only public key)[0..<15].
/// Accept only the canonical HTTP spelling; aliases never enter ordinary URLSession.
public struct FipsEndpoint: Hashable, Sendable {
    public let origin: String
    public let host: String
    public let peerNpub: String
    public let port: Int
    public let address: Data
    public var ipv6: String {
        stride(from: 0, to: 16, by: 2).map { String(UInt16(address[$0]) << 8 | UInt16(address[$0 + 1]), radix: 16) }.joined(separator: ":")
    }
    public static func isProtected(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host == "fips" || host.hasSuffix(".fips")
    }
    public init(_ url: URL) throws {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = c.host,
              c.scheme == "http", c.user == nil, c.password == nil, c.fragment == nil,
              host.hasSuffix(".fips"), host == host.lowercased(),
              let authority = url.absoluteString.split(separator: "/", omittingEmptySubsequences: false).dropFirst(2).first,
              String(authority) == host + (c.port.map { ":\($0)" } ?? "") else { throw TowerError.fipsNotSupported }
        let peer = String(host.dropLast(5))
        guard let key = Bech32.decode(peer), key.hrp == "npub", key.data.count == 32,
              Bech32.encode(hrp: "npub", data: key.data) == peer,
              (1...65535).contains(c.port ?? 80) else { throw TowerError.fipsNotSupported }
        self.host = host; self.peerNpub = peer; self.port = c.port ?? 80
        self.origin = "http://" + host + (port == 80 ? "" : ":\(port)")
        self.address = Data([0xfd]) + Data(SHA256.hash(data: key.data).prefix(15))
    }
}
