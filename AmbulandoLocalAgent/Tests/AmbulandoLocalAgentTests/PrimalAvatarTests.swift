import Foundation
import ImageIO
import XCTest
@testable import AmbulandoLocalAgent

final class PrimalAvatarTests: XCTestCase {
    func testPublicUploadContract() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 1024, height: 512, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
        let metadata = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: "private-caption"]]
        CGImageDestinationAddImage(dest, try XCTUnwrap(context.makeImage()), metadata as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        XCTAssertNotNil(try Data(contentsOf: file).range(of: Data("private-caption".utf8)))
        let image = try PrimalAvatar(file: file)
        XCTAssertNil(image.bytes.range(of: Data("private-caption".utf8)))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(image.bytes as CFData, nil))
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(source, 0, nil)?.width, 512)
        let agent = try LocalAgentIdentity.loadOrCreate(secretStore: InMemorySecretStore())
        XCTAssertThrowsError(try agent.authorizeAvatar(npub: "other", hash: image.hash))
        XCTAssertThrowsError(try agent.authorizeAvatar(npub: agent.npub, hash: "bad"))
        let event = try agent.authorizeAvatar(npub: agent.npub, hash: image.hash)
        XCTAssertTrue(NostrSerialization.verify(event))
        XCTAssertEqual(event.pubkey, agent.publicKeyHex)
        XCTAssertEqual(event.kind, 24242)
        XCTAssertEqual(event.tags, [["t", "upload"], ["x", SHA256Hex.of(image.bytes)],
            ["server", "blossom.primal.net"], ["expiration", String(event.created_at + 120)]])
        let url = "https://blossom.primal.net/\(image.hash).png"
        func descriptor(_ asset: String, _ hash: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["url": asset, "sha256": hash,
                "size": image.bytes.count, "type": "image/png"])
        }
        let delegated = try await image.upload(authorize: { hash in
            XCTAssertEqual(hash, image.hash)
            return event
        }, transport: { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-SHA-256"), image.hash)
            return (201, try descriptor(url, image.hash))
        })
        XCTAssertEqual(delegated.absoluteString, url)
        do {
            _ = try await image.upload(authorize: { _ in throw LocalAgentError.message("locked") }, transport: { _ in
                XCTFail("Transport called when authorizer failed")
                return (200, Data())
            })
            XCTFail("Failed authorization uploaded image")
        } catch is LocalAgentError {}
        let result = try await image.upload(event: event) { request in
            XCTAssertEqual(request.url?.absoluteString, "https://blossom.primal.net/upload")
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.httpBody, image.bytes)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/png")
            let auth = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertTrue(auth.hasPrefix("Nostr "))
            let signed = try XCTUnwrap(Data(base64Encoded: String(auth.dropFirst(6))))
            XCTAssertEqual(try JSONDecoder().decode(NostrEvent.self, from: signed), event)
            return (201, try descriptor(url, image.hash))
        }
        XCTAssertEqual(result.absoluteString, url)
        for reply in [(401, try descriptor(url, image.hash)), (200, Data()),
                      (200, try descriptor(url, "wrong")), (200, try descriptor(url + "?x", image.hash)),
                      (200, try descriptor("https://elsewhere.invalid/a.png", image.hash)),
                      (200, try descriptor(url.replacingOccurrences(of: "https:", with: "http:"), image.hash))] {
            do {
                _ = try await image.upload(event: event) { _ in reply }
                XCTFail("Unexpected acceptance")
            } catch is LocalAgentError {}
        }
        let cancelled = Task {
            try await image.upload(event: event) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return (200, try descriptor(url, image.hash))
            }
        }
        do { _ = try await cancelled.value; XCTFail("Cancelled upload returned a URL") }
        catch is CancellationError {}
        try Data("invalid".utf8).write(to: file)
        XCTAssertThrowsError(try PrimalAvatar(file: file))
        try Data(count: 10_000_001).write(to: file)
        XCTAssertThrowsError(try PrimalAvatar(file: file))
    }
}
