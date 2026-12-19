import Foundation
import AmbulandoCore
import ImageIO
import UniformTypeIdentifiers

public struct PrimalAvatar: Sendable {
    let bytes: Data
    let hash: String

    public init(file: URL) throws {
        let invalid = LocalAgentError.message("Choose a single JPEG, PNG or HEIC image up to 10 MB and 40 megapixels.")
        let limit = 10_000_000
        guard file.isFileURL, try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw invalid }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let input = try handle.read(upToCount: limit + 1), input.count <= limit,
              let source = CGImageSourceCreateWithData(input as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              [UTType.jpeg, .png, .heic].contains(where: { $0.identifier == type }),
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              (1...16384).contains(width), (1...16384).contains(height), width * height <= 40_000_000 else { throw invalid }
        try Task.checkCancellation()
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 512]
        // Repaint into fresh sRGB pixels so even embedded color profiles stay local.
        let output = NSMutableData()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { throw invalid }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let pixels = context.makeImage() else { throw invalid }
        CGImageDestinationAddImage(destination, pixels, nil)
        guard CGImageDestinationFinalize(destination), output.length <= 2_000_000 else { throw invalid }
        bytes = output as Data
        hash = SHA256Hex.of(bytes)
    }

    /// The signed-in Mac user explicitly approved publication of this image.
    public func uploadThumbnail(identity: IdentityService, signer: String) async throws -> URL {
        let event = try await thumbnailAuthorization(identity: identity, signer: signer)
        return try await upload(event: event)
    }

    func thumbnailAuthorization(identity: IdentityService, signer: String) async throws -> NostrEvent {
        try Task.checkCancellation()
        guard let key = AmbulandoCore.NostrKeys.publicKeyHex(npub: signer) else { throw IdentityError.signerMismatch }
        let expires = Int(Date().timeIntervalSince1970) + 120
        let tags = [["t", "upload"], ["x", hash], ["server", "blossom.primal.net"], ["expiration", String(expires)]]
        let event = try await identity.signForBrowser(.init(kind: 24242, tags: tags, content: "Upload app thumbnail"),
                                                      expectedPublicKey: key)
        return NostrEvent(id: event.id, pubkey: event.pubkey, created_at: Int64(event.created_at),
                          kind: event.kind, tags: event.tags, content: event.content, sig: event.sig)
    }

    func upload(event: NostrEvent, transport: (URLRequest) async throws -> (Int, Data) = PrimalAvatar.put) async throws -> URL {
        try Task.checkCancellation()
        let token = try JSONEncoder().encode(event).base64EncodedString()
        var request = URLRequest(url: URL(string: "https://blossom.primal.net/upload")!)
        request.httpMethod = "PUT"
        request.httpBody = bytes
        request.setValue("image/png", forHTTPHeaderField: "Content-Type")
        request.setValue(hash, forHTTPHeaderField: "X-SHA-256")
        request.setValue("Nostr " + token, forHTTPHeaderField: "Authorization")
        let (status, body) = try await transport(request)
        try Task.checkCancellation()
        struct Blob: Decodable { let url, sha256, type: String; let size: Int }
        guard [200, 201].contains(status),
              let blob = try? JSONDecoder().decode(Blob.self, from: body),
              blob.sha256 == hash, blob.size == bytes.count, blob.type == "image/png",
              blob.url == "https://blossom.primal.net/\(hash).png", let url = URL(string: blob.url)
        else { throw LocalAgentError.message("Primal did not confirm the avatar.") }
        return url
    }

    private static func put(_ request: URLRequest) async throws -> (Int, Data) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 60
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request)
        var body = Data()
        for try await byte in stream {
            guard body.count < 16384 else { throw URLError(.dataLengthExceedsMaximum) }
            body.append(byte)
        }
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, body)
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
