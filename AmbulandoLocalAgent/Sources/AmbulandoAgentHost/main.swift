import AmbulandoLocalAgent
import Foundation
import Security

private func defaultPrivateRoot() -> URL {
    if let override = ProcessInfo.processInfo.environment["AMBULANDO_AGENT_HOME"], !override.isEmpty {
        return URL(fileURLWithPath: override, isDirectory: true)
    }
    let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return appSupport.appendingPathComponent("AmbulandoLocalAgent", isDirectory: true)
}

@main
struct AmbulandoAgentHostMain {
    static func main() async {
        guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { exit(1) }
        let args = Array(CommandLine.arguments.dropFirst())
        let root = defaultPrivateRoot()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        do {
            if args.contains("--vault-status") {
                let store = EncryptedLocalAgentSecretStore(hostRoot: root)
                print(store.diagnosticsSummary())
                exit(store.isReadyForVaultOperations() ? 0 : 1)
            }

            if args.contains("--keychain-test-read") {
                guard let idx = args.firstIndex(of: "--keychain-test-read"), args.count > idx + 2 else {
                    fputs("Usage: --keychain-test-read <service> <account>\n", stderr)
                    exit(2)
                }
                let service = args[idx + 1]
                let account = args[idx + 2]
                let store = EncryptedLocalAgentSecretStore(hostRoot: root)
                if let data = try store.read(service: service, account: account) {
                    print("FOUND \(data.count) bytes")
                    exit(0)
                } else {
                    print("NOT_FOUND")
                    exit(3)
                }
            }

            if args.contains("--keychain-test-delete") {
                guard let idx = args.firstIndex(of: "--keychain-test-delete"), args.count > idx + 2 else {
                    fputs("Usage: --keychain-test-delete <service> <account>\n", stderr)
                    exit(2)
                }
                let store = EncryptedLocalAgentSecretStore(hostRoot: root)
                try store.delete(service: args[idx + 1], account: args[idx + 2])
                print("DELETED")
                exit(0)
            }

            let diagnosticFlags: Set<String> = ["--probe", "--health"]
            let keys = AgentDataProtectionWrappingKeyStore()
            let secretStore = EncryptedLocalAgentSecretStore(hostRoot: root, wrappingKeys: keys)
            if args.contains(where: diagnosticFlags.contains) {
                let migration = secretStore.migrateLegacyAgents(hostRoot: root)
                if let paused = migration.pausedReason {
                    throw LocalAgentError.message(paused)
                }
            }
            let engine = args.contains(where: diagnosticFlags.contains) ? try LocalAgentHostEngine(privateRoot: root, secretStore: secretStore) : nil

            if args.contains("--probe") {
                guard let runner = engine?.piRunner else {
                    fputs("Pi Durable runtime not located.\n", stderr)
                    exit(1)
                }
                let probe = try await runner.probe()
                let data = try encoder.encode(probe)
                print(String(decoding: data, as: UTF8.self))
                exit(0)
            }

            if args.contains("--health") {
                let snap = try await engine!.healthSnapshot()
                let data = try encoder.encode(snap)
                print(String(decoding: data, as: UTF8.self))
                exit(0)
            }

            // Default / --daemon mode: boot engine, start authenticated IPC control server, run until SIGTERM/SIGINT.
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let lease = open(root.appendingPathComponent("host.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard lease >= 0, flock(lease, LOCK_EX | LOCK_NB) == 0 else { exit(1) }
            try AgentKeyChannel.prepare(root: root, store: secretStore, keys: keys)
            let descriptorURL = root.appendingPathComponent("control-endpoint.json")
            // One engine per configured agent (own identity, base folder, provider and grants); the original agent keeps the host root.
            let baseParent = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ambulando", isDirectory: true)
            let registry = try LocalAgentRegistry(hostRoot: root, baseParent: baseParent, secretStore: secretStore)
            try await registry.bootAll(installSystemObservers: true)
            await registry.startControlPlaneIfPaired()
            do { try await registry.listenForRoutines() }
            catch { fputs("AmbulandoAgentHost: Routine listener unavailable. Check application support permissions and reopen Ambulando.\n", stderr) }
            // Helper-launched CLI jobs reach this agent's signer only through per-job bridge sessions.
            do { try HostLaunchBridge.shared.listen(store: secretStore, registry: registry) }
            catch { fputs("AmbulandoAgentHost: CLI host bridge unavailable\n", stderr) }
            let ipcServer = try HostControlServer(registry: registry, descriptorURL: descriptorURL)
            let descriptor = try await ipcServer.start()

            let readyLine = String(decoding: try JSONEncoder().encode(descriptor), as: UTF8.self)
            fputs("AMBULANDO_AGENT_HOST_READY port=\(descriptor.port) pid=\(descriptor.pid) npub=\(descriptor.agentNpub)\n", stderr)
            if args.contains("--print-descriptor") {
                print(readyLine)
                fflush(stdout)
            }

            signal(SIGTERM, SIG_IGN)
            signal(SIGINT, SIG_IGN)
            let sigQueue = DispatchQueue(label: "studio.otherstuff.ambulando.local-agent.signals")
            let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: sigQueue)
            let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: sigQueue)
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                final class Once: @unchecked Sendable {
                    let lock = NSLock()
                    var done = false
                    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
                }
                let once = Once()
                let finish = {
                    if once.claim() {
                        continuation.resume()
                    }
                }
                term.setEventHandler(handler: finish)
                intr.setEventHandler(handler: finish)
                term.resume()
                intr.resume()
            }
            term.cancel()
            intr.cancel()
            ipcServer.stop()
            HostLaunchBridge.shared.stop()
            await registry.shutdownAll()
            exit(0)
        } catch {
            fputs("AmbulandoAgentHost error: \(SecretRedactor.redact(error.localizedDescription))\n", stderr)
            exit(1)
        }
    }
}
