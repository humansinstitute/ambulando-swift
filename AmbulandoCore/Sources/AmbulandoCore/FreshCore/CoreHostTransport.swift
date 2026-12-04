import Foundation

/// Autopilot has its own routes and origin policy. Retain the original network and full selected app boundary.
struct CoreHostTransport: HTTPTransport {
    let base: HTTPTransport
    let app: CoreApplicationClient
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await app.requireBoundary()
        let result = try await base.send(request)
        try await app.requireBoundary()
        return result
    }
}
