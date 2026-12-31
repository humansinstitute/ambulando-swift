import Foundation

/// Only for Mac pairing. Check after request signing and again before consuming
/// the response. A request already handed to the transport may still commit.
public struct PairingTransport: HTTPTransport {
    private let base: any HTTPTransport
    private let check: @MainActor @Sendable () throws -> Void

    public init(base: any HTTPTransport, check: @escaping @MainActor @Sendable () throws -> Void) {
        self.base = base
        self.check = check
    }

    @MainActor public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        try check()
        let response = try await base.send(request)
        try Task.checkCancellation()
        try check()
        return response
    }
}
