import AmbulandoCore
import Foundation
import Vision

/// Reads exactly one QR payload from a user-chosen image. Shared by Add workspace and Grandparent Chat.
enum QRImageReader {
    static func read(_ url: URL) throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(url: url).perform([request])
        let codes = request.results ?? []
        guard codes.count == 1, let value = codes.first?.payloadStringValue else {
            throw TowerError.descriptor("choose an image containing exactly one connection code")
        }
        return value
    }
}
