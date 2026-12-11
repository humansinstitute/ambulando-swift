import Foundation
import ServiceManagement

/// The helper starts at login by registering itself as a login item. It has to do this itself: a sandboxed Ambulando.app cannot
/// register an unsandboxed LaunchAgent (macOS refuses it: "target executable must be sandboxed because the app is sandboxed").
public enum LocalAgentLoginItem {
    public enum Status: String, Codable, Sendable { case enabled, requiresApproval = "requires_approval", notRegistered = "not_registered", notFound = "not_found", unavailable }

    /// Only a helper running as an app bundle can be a login item; the bare executable used in tests and tools cannot.
    public static var isAppBundle: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    public static func status() -> Status {
        guard isAppBundle else { return .unavailable }
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .notFound
        @unknown default: return .unavailable
        }
    }

    @discardableResult
    public static func set(enabled: Bool) throws -> Status {
        guard isAppBundle else { throw LocalAgentError.message("The agent helper is not running as an app, so it cannot be a login item.") }
        let service = SMAppService.mainApp
        if enabled { if service.status != .enabled { try service.register() } }
        else if service.status == .enabled || service.status == .requiresApproval { try service.unregister() }
        return status()
    }
}
