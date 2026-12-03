import AppKit
import Darwin

/// Content-free, bounded evidence for a recurrence. No accounts, record IDs, text, URLs or credentials.
/// A watchdog can write while the main thread is stuck; its breadcrumb stack is the last measured
/// UI owner, NOT a sample of the stalled thread. Use macOS `sample` for the latter.
final class MacHangDiagnostics: @unchecked Sendable {
    static let shared = MacHangDiagnostics()
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    // Uptime deliberately excludes sleep; wake must not be diagnosed as time spent hung.
    private static var uptime: Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
    private var beat = MacHangDiagnostics.uptime
    private var lastStackAt = 0.0
    private var owner = "startup"
    private var stack: [String] = []
    private var mode = "startup"
    private var reported = false
    private var writes = 0
    private var timer: DispatchSourceTimer?
    private var heartbeat: Timer?
    private var wakeObserver: NSObjectProtocol?

    /// Last 48 content-free Deck lifecycle events. Identity values are used only for in-memory equality;
    /// neither they nor record content are retained in exported events. Generations are process-local counters.
    private var deckIdentity: AnyHashable?
    private var deckOwner: ObjectIdentifier?
    private var deckGeneration: UInt64 = 0
    private var deckRenderedLoaded: Bool?
    private var deckSelectedAt = MacHangDiagnostics.uptime
    private var deckEvents: [(at: Double, generation: UInt64, event: DeckEvent)] = []
    enum DeckEvent: String { case selected, started, readBegan, readFinished, readFailed, accepted, paused, renderedLoading, renderedLoaded }

    func deckSelection(_ identity: AnyHashable, owner: ObjectIdentifier, loaded: Bool? = nil) {
        lock.withLock {
            if deckIdentity != identity || deckOwner != owner {
                deckIdentity = identity; deckOwner = owner; deckRenderedLoaded = nil
                deckGeneration &+= 1; deckSelectedAt = Self.uptime
                appendDeck(.selected, generation: deckGeneration)
            }
            if let loaded, loaded != deckRenderedLoaded {
                deckRenderedLoaded = loaded
                appendDeck(loaded ? .renderedLoaded : .renderedLoading, generation: deckGeneration)
            }
        }
    }

    func deckStart(_ identity: AnyHashable, owner: ObjectIdentifier) -> UInt64 {
        deckSelection(identity, owner: owner)
        return lock.withLock {
            appendDeck(.started, generation: deckGeneration)
            return deckGeneration
        }
    }

    func deckEvent(_ event: DeckEvent, generation: UInt64) {
        lock.withLock { appendDeck(event, generation: generation) }
    }

    private func appendDeck(_ event: DeckEvent, generation: UInt64) {
        deckEvents.append((Self.uptime, generation, event))
        if deckEvents.count > 48 { deckEvents.removeFirst(deckEvents.count - 48) }
    }

    /// Available through Settings → Export diagnostics even when only the Inbox is stalled.
    func deckDiagnosticsText() -> String {
        lock.withLock {
            let now = Self.uptime
            var lines = ["", "Mac Deck lifecycle (latest 48 events; process-local generations; no record identities)",
                         "Selected generation: \(deckGeneration); selection age ms: \(Int((now - deckSelectedAt) * 1000))"]
            lines += deckEvents.map { "ageMs=\(Int(max(0, now - $0.at) * 1000)) generation=\($0.generation) event=\($0.event.rawValue)" }
            return lines.joined(separator: "\n") + "\n"
        }
    }

    func mark(_ label: StaticString) {
        let name = label.description
        let now = Self.uptime
        lock.lock()
        counts[name, default: 0] += 1
        let capture = now - lastStackAt >= 10
        lock.unlock()
        if capture {
            let frames = Thread.callStackSymbols.prefix(20).map { $0.replacingOccurrences(of: NSHomeDirectory(), with: "~") }
            lock.withLock { lastStackAt = now; owner = name; stack = frames }
        }
    }

    func gauge(_ label: StaticString, _ value: Int) { lock.withLock { counts[label.description] = value } }
    func adjust(_ label: StaticString, by delta: Int) { lock.withLock { counts[label.description, default: 0] += delta } }

    func snapshot() -> [String: Int] { lock.withLock { counts } }

    @MainActor func start() {
        guard heartbeat == nil else { return }
        let pulse = Timer(timeInterval: 0.5, repeats: true) { [self] _ in
            let currentMode = RunLoop.current.currentMode?.rawValue ?? "none"
            lock.withLock { beat = Self.uptime; mode = currentMode; reported = false }
        }
        // Divider and menu tracking must keep ticking too; default-mode-only timers report false hangs.
        RunLoop.main.add(pulse, forMode: .common)
        RunLoop.main.add(pulse, forMode: .eventTracking)
        heartbeat = pulse
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [self] _ in
            lock.withLock { beat = Self.uptime; reported = false }
        }
        let worker = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "studio.otherstuff.ambulando.hang-diagnostics", qos: .utility))
        worker.schedule(deadline: .now() + 1, repeating: 1)
        worker.setEventHandler { @Sendable [self] in check() }
        timer = worker
        worker.resume()
    }

    private func check() {
        let now = Self.uptime
        lock.lock()
        let delay = now - beat
        guard delay >= 4, !reported, writes < 8 else { lock.unlock(); return }
        reported = true
        let slot = writes; writes += 1
        let evidence: [String: Any] = ["version": 1, "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "timestamp": ISO8601DateFormatter().string(from: Date()), "heartbeatDelaySeconds": delay,
            "lastRunLoopMode": mode, "counts": counts, "lastMeasuredOwner": owner,
            "breadcrumbStackAgeSeconds": now - lastStackAt, "breadcrumbStackNotHangSample": stack]
        lock.unlock()
        // Fixed eight slots across launches, atomic replacement, at most 16 KiB each. Caches are expendable.
        guard let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let directory = root.appendingPathComponent("AmbulandoHangDiagnostics", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys])
            guard data.count <= 16_384 else { return }
            try data.write(to: directory.appendingPathComponent("hang-\(slot).json"), options: .atomic)
        } catch { /* Diagnostics must never interfere with app work. */ }
    }
}
