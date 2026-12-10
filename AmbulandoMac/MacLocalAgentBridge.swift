import Foundation
import ServiceManagement

/// WP1 -> WP6 bridge inside the sandboxed Mac app for registering the companion LaunchAgent
/// (`studio.otherstuff.ambulando.mac.agent-host`) via `SMAppService.agent` and reading its IPC endpoint.
@MainActor
@Observable
final class MacLocalAgentBridge {
    static let launchAgentPlistName = "studio.otherstuff.ambulando.mac.agent-host.plist"

    enum RegistrationStatus: String, Sendable {
        case notRegistered
        case enabled
        case requiresApproval
        case notFound
        case unknown
    }

    private(set) var registrationStatus: RegistrationStatus = .notRegistered
    private(set) var lastError: String?

    init() {
        refreshRegistrationStatus()
    }

    func refreshRegistrationStatus() {
        let service = SMAppService.agent(plistName: Self.launchAgentPlistName)
        switch service.status {
        case .notRegistered: registrationStatus = .notRegistered
        case .enabled: registrationStatus = .enabled
        case .requiresApproval: registrationStatus = .requiresApproval
        case .notFound: registrationStatus = .notFound
        @unknown default: registrationStatus = .unknown
        }
    }

    func registerCompanionHost() {
        let service = SMAppService.agent(plistName: Self.launchAgentPlistName)
        do {
            try service.register()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        refreshRegistrationStatus()
    }

    func unregisterCompanionHost() {
        let service = SMAppService.agent(plistName: Self.launchAgentPlistName)
        do {
            try service.unregister()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        refreshRegistrationStatus()
    }
}
