#if os(iOS)
import AmbulandoCore
import Foundation
import NetworkExtension
import Observation

@MainActor @Observable
final class IPhoneFipsVPN {
    private let transport: NativeFipsTransport
    private let providerID = "studio.otherstuff.ambulando.native.FipsPacketTunnel"
    @ObservationIgnored private var manager: NETunnelProviderManager?
    @ObservationIgnored private var watcher: Task<Void, Never>?
    private(set) var busy = false
    private(set) var status: NEVPNStatus = .disconnected
    private(set) var changing = false
    private(set) var ready = false
    private(set) var error: String?
    var onConnect: (() -> Void)?

    var canStop: Bool {
        status == .connected || status == .connecting || status == .reasserting
    }

    var statusText: String {
        switch status {
        case .connected: ready ? "Connected" : "Checking tunnel"
        case .connecting: "Connecting"
        case .disconnecting: "Disconnecting"
        case .reasserting: "Reconnecting"
        default: changing ? "Updating VPN settings" : "Stopped"
        }
    }

    init(transport: NativeFipsTransport) {
        self.transport = transport
        watcher = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .NEVPNStatusDidChange) {
                guard let self else { return }
                await self.refresh()
            }
        }
    }

    private func ownManager() async throws -> NETunnelProviderManager? {
        try await NETunnelProviderManager.loadAllFromPreferences().first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerID
        }
    }

    func refresh() async {
        #if !targetEnvironment(simulator)
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if manager == nil { manager = try await ownManager() }
            try await updateStatus()
        } catch {
            setReady(nil)
            self.error = "Ambulando could not verify its FIPS VPN. Check iOS VPN settings, then stop and start FIPS again."
        }
        #endif
    }

    func start() async {
        guard !busy, !changing else { return }
        busy = true
        changing = true
        error = nil
        defer { busy = false; changing = false }
        #if targetEnvironment(simulator)
        error = "FIPS VPN requires a physical iPhone or iPad."
        #else
        do {
            let profile = try await ownManager() ?? NETunnelProviderManager()
            manager = profile
            let connection = profile.connection
            if connection.status != .connected && connection.status != .connecting && connection.status != .reasserting {
                if connection.status == .disconnecting {
                    try await waitFor(.disconnected, seconds: 10)
                }
                if profile.protocolConfiguration == nil || !profile.isEnabled {
                    let config = NETunnelProviderProtocol()
                    config.providerBundleIdentifier = providerID
                    config.serverAddress = "FIPS mesh"
                    config.disconnectOnSleep = false
                    config.includeAllNetworks = false
                    profile.protocolConfiguration = config
                    profile.localizedDescription = "Ambulando FIPS"
                    profile.isEnabled = true
                    do { try await profile.saveToPreferences() }
                    catch {
                        manager = nil
                        self.error = "iOS could not save the Ambulando VPN. Tap Start FIPS again and choose Allow when asked to add VPN configurations."
                        return
                    }
                    try await profile.loadFromPreferences()
                }
                try profile.connection.startVPNTunnel()
            }
            try await waitFor(.connected, seconds: 25)
            try await updateStatus()
        } catch {
            setReady(nil)
            status = manager?.connection.status ?? .disconnected
            self.error = "FIPS could not connect. Check the active VPN in iOS Settings, then stop and start Ambulando FIPS again."
        }
        #endif
    }

    func stop() async {
        guard !busy, !changing else { return }
        busy = true
        changing = true
        error = nil
        defer { busy = false; changing = false }
        setReady(nil)
        manager?.connection.stopVPNTunnel()
        do { try await waitFor(.disconnected, seconds: 10) }
        catch { self.error = "Ambulando FIPS is still stopping. Check iOS VPN settings and try again." }
    }

    private func waitFor(_ target: NEVPNStatus, seconds: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        repeat {
            status = manager?.connection.status ?? .disconnected
            if status == target || (target == .disconnected && status == .invalid) { return }
            try await Task.sleep(for: .milliseconds(250))
        } while ContinuousClock.now < deadline
        throw URLError(.timedOut)
    }

    private func updateStatus() async throws {
        let previous = status
        status = manager?.connection.status ?? .disconnected
        guard status == .connected, let session = manager?.connection as? NETunnelProviderSession else {
            setReady(nil)
            if previous == .connected && status == .disconnected {
                error = "Ambulando FIPS disconnected. Check the active VPN in iOS Settings before starting FIPS again."
            }
            return
        }
        let (reply, continuation) = AsyncStream<Data?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        try session.sendProviderMessage(Data("interfaceAddress".utf8)) {
            continuation.yield($0)
            continuation.finish()
        }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(3))
            continuation.finish()
        }
        defer { timeout.cancel() }
        var iterator = reply.makeAsyncIterator()
        let data = await iterator.next() ?? nil
        status = session.status
        guard status == .connected, let data, let address = String(data: data, encoding: .utf8) else {
            throw URLError(.cannotConnectToHost)
        }
        error = nil
        setReady(address)
        guard ready else { throw URLError(.cannotConnectToHost) }
    }

    private func setReady(_ address: String?) {
        let connected = transport.setTunnelAddress(address)
        let justConnected = connected && !ready
        ready = connected
        if justConnected { onConnect?() }
    }
}
#endif
