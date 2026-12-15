import Foundation

public struct AgentCapacity: Codable, Equatable, Sendable {
    public var agents = 10
    public var functions = 5
    public var reserved = 2
    public var queued = 500
    public var runs = 1
    public var missed = "catch_up_once"

    public init() {}

    enum CodingKeys: String, CodingKey {
        case agents = "max_agent_jobs", functions = "max_function_jobs"
        case reserved = "reserved_interactive", queued = "max_queued_jobs"
        case runs = "max_runs_per_routine", missed = "missed_schedule"
    }

    public var valid: Bool {
        [agents, functions, queued, runs].allSatisfy { (1...Int(Int32.max)).contains($0) }
            && (0..<agents).contains(reserved)
            && ["catch_up_once", "catch_up_all", "skip"].contains(missed)
    }
}

/// One per helper registry. Only transient permits live here. Existing SQLite
/// jobs remain the source of queued work, including after a process restart.
public final class AgentCapacityPool: @unchecked Sendable {
    struct Ticket: Sendable {
        let id = UUID()
        let lane: [String]
        let interactive: Bool
        let created: Double
        let signal = AsyncStream<Void>.makeStream()
    }
    private let lock = NSLock()
    private var limits = AgentCapacity()
    private var pending = [Ticket]()
    private var running = [UUID: Ticket]()
    private var waiting = [UUID: Ticket]()
    private var stores = [String: LocalAgentDatabase]()

    public init() {}

    func register(_ db: LocalAgentDatabase) {
        lock.withLock { stores[db.path] = db }
    }

    func unregister(_ db: LocalAgentDatabase) {
        lock.withLock { stores[db.path] = nil }
    }

    func configure(_ value: AgentCapacity) throws {
        guard value.valid else { throw LocalAgentError.message("Invalid execution settings.") }
        lock.withLock {
            limits = value
            drain()
        }
    }

    struct Full: Error, LocalizedError {
        var errorDescription: String? { "Agent queue full. Try again when a job starts." }
    }

    var settings: AgentCapacity { lock.withLock { limits } }

    // Hold across step boundaries, independently of worker permits.
    private var activeRuns = [[String]: Int]()
    func reserveRun(_ key: [String], maximum: Int) throws {
        try lock.withLock {
            guard activeRuns[key, default: 0] < min(maximum, limits.runs) else { throw Full() }
            activeRuns[key, default: 0] += 1
        }
    }

    func releaseRun(_ key: [String]) {
        lock.withLock {
            activeRuns[key, default: 0] -= 1
            if activeRuns[key] == 0 { activeRuns[key] = nil }
        }
    }

    // Routine tickets have no local SQLite queue row. Count them once
    // alongside ordinary jobs under the same admission lock.
    private var routineTickets = Set<UUID>()

    private var fxPending = [Ticket]()
    private var fxRunning = Set<UUID>()

    func submitRoutine(_ ticket: Ticket, function: Bool = false) throws {
        if function {
            try admit {
                fxPending.append(ticket)
                drain()
            }
            return
        }
        try admit {
            routineTickets.insert(ticket.id)
            pending.append(ticket)
            drain()
        }
    }

    func admit<T>(_ insert: () throws -> T) throws -> T {
        try lock.withLock {
            var count = fxPending.count + waiting.count + pending.filter { routineTickets.contains($0.id) }.count
            guard count < limits.queued else { throw Full() }
            for db in stores.values {
                count += try db.countJobs(status: "queued")
                if count >= limits.queued { throw Full() }
            }
            return try insert()
        }
    }

    func hasPermit(_ ticket: Ticket) -> Bool { lock.withLock { running[ticket.id] != nil } }
    func submit(_ ticket: Ticket) {
        lock.withLock {
            pending.append(ticket)
            drain()
        }
    }

    func pause(_ ticket: Ticket) {
        lock.withLock {
            waiting[ticket.id] = running.removeValue(forKey: ticket.id)
            drain()
        }
    }

    func resume(_ ticket: Ticket) {
        lock.withLock {
            guard waiting[ticket.id] != nil else { return }
            pending.insert(ticket, at: 0)
            drain()
        }
    }

    func finish(_ ticket: Ticket) {
        lock.withLock {
            fxPending.removeAll { $0.id == ticket.id }
            fxRunning.remove(ticket.id)
            routineTickets.remove(ticket.id)
            pending.removeAll { $0.id == ticket.id }
            running[ticket.id] = nil
            waiting[ticket.id] = nil
            ticket.signal.continuation.finish()
            drain()
        }
    }

    // FIFO within a conversation. An interactive head gets a 30 second
    // advantage, so newer chat cannot indefinitely overtake older work.
    private func drain() {
        while fxRunning.count < limits.functions, !fxPending.isEmpty {
            let next = fxPending.removeFirst()
            fxRunning.insert(next.id)
            next.signal.continuation.yield()
        }
        while running.count < limits.agents {
            let background = running.values.filter { !$0.interactive }.count
            var seen = Set(running.values.map(\.lane))
            var best: Int?
            var rank = Double.infinity
            for (index, job) in pending.enumerated() {
                guard seen.insert(job.lane).inserted,
                      !waiting.values.contains(where: { $0.lane == job.lane && $0.id != job.id }),
                      job.interactive || background < limits.agents - limits.reserved else { continue }
                let score = job.created - (job.interactive ? 30 : 0)
                if score < rank { best = index; rank = score }
            }
            guard let best else { break }
            let next = pending.remove(at: best)
            waiting[next.id] = nil
            running[next.id] = next
            next.signal.continuation.yield()
        }
    }
}

/// Read-through cache of a verified owner row, never a source of pending edits.
public struct DeviceCapacity: Codable, Equatable, Sendable {
    public let device: String
    public let scope: String
    public let revision: Int64
    public let limits: AgentCapacity

    public init(device: String, scope: String, revision: Int64, limits: AgentCapacity) {
        self.device = device
        self.scope = scope
        self.revision = revision
        self.limits = limits
    }
}
