#if DEBUG
import AppKit
import AmbulandoCore

/// Explicit opt-in smoke check in the sandboxed Test bundle; never imports or uses a user identity.
@MainActor
enum MacFipsCheck {
    static func runIfRequested() -> Bool {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".test") == true,
              ProcessInfo.processInfo.arguments.contains("-AmbulandoMacFipsCheck"),
              let selected = ProcessInfo.processInfo.environment["AMBULANDO_LIVE_FIPS_ORIGIN"] else { return false }
        Task {
            let transport = MacFipsTransport()
            transport.setUnlocked(true)
            defer { transport.revoke() }
            do {
                let origin = try TowerOrigin(selected)
                guard origin.isFips else { throw TowerError.unsafeOrigin }
                transport.approve(origin)
                let api = TowerAPI(client: TowerClient(origin: origin, transport: transport, signer: nil))
                let descriptor = try await api.descriptor()
                guard descriptor.advertisesFIPS else { throw TowerError.descriptor("FIPS transport missing") }
                transport.revoke()
                do { _ = try await api.descriptor(); throw TowerError.descriptor("revocation failed") }
                catch is MacFipsError { }
                print("FIPS_SANDBOX_CHECK passed: pinned descriptor, selected transport binding and revocation; no user credential or Browser")
                fflush(stdout)
                NSApp.terminate(nil)
            } catch {
                print("FIPS_SANDBOX_CHECK failed: \(error.localizedDescription)")
                fflush(stdout)
                exit(1)
            }
        }
        return true
    }
}
#endif
