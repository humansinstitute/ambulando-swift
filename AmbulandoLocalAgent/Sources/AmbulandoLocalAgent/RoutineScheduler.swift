import RoutineStorage
import CryptoKit
import Foundation

struct RoutineSchedule: Codable, Sendable {
    let timezone: String
    let weekdays: [Int] // ISO Monday = 1
    let hour, minute: Int
    var missed: String?
    var runs: Int?
    var extraConfig: [String: RoutineJSONValue]? = nil

    private struct DynamicKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private static let knownKeys: Set<String> = ["timezone", "weekdays", "hour", "minute", "missed", "runs"]

    init(timezone: String, weekdays: [Int], hour: Int, minute: Int, missed: String? = nil,
         runs: Int? = nil, extraConfig: [String: RoutineJSONValue]? = nil) {
        self.timezone = timezone
        self.weekdays = weekdays
        self.hour = hour
        self.minute = minute
        self.missed = missed
        self.runs = runs
        self.extraConfig = extraConfig
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicKey.self)
        timezone = try container.decode(String.self, forKey: DynamicKey(stringValue: "timezone")!)
        weekdays = try container.decode([Int].self, forKey: DynamicKey(stringValue: "weekdays")!)
        hour = try container.decode(Int.self, forKey: DynamicKey(stringValue: "hour")!)
        minute = try container.decode(Int.self, forKey: DynamicKey(stringValue: "minute")!)
        missed = try container.decodeIfPresent(String.self, forKey: DynamicKey(stringValue: "missed")!)
        runs = try container.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "runs")!)
        var extra = [String: RoutineJSONValue]()
        for key in container.allKeys where !Self.knownKeys.contains(key.stringValue) {
            extra[key.stringValue] = try container.decode(RoutineJSONValue.self, forKey: key)
        }
        extraConfig = extra.isEmpty ? nil : extra
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicKey.self)
        if let extraConfig {
            for (k, v) in extraConfig where !Self.knownKeys.contains(k) {
                try container.encode(v, forKey: DynamicKey(stringValue: k)!)
            }
        }
        try container.encode(timezone, forKey: DynamicKey(stringValue: "timezone")!)
        try container.encode(weekdays, forKey: DynamicKey(stringValue: "weekdays")!)
        try container.encode(hour, forKey: DynamicKey(stringValue: "hour")!)
        try container.encode(minute, forKey: DynamicKey(stringValue: "minute")!)
        if let missed { try container.encode(missed, forKey: DynamicKey(stringValue: "missed")!) }
        if let runs { try container.encode(runs, forKey: DynamicKey(stringValue: "runs")!) }
    }

    func configObject() -> RoutineObject {
        var fields: RoutineObject = [:]
        if let extraConfig {
            for (k, v) in extraConfig where !Self.knownKeys.contains(k) {
                fields[k] = v.anyValue
            }
        }
        fields["timezone"] = timezone
        fields["weekdays"] = weekdays
        fields["hour"] = hour
        fields["minute"] = minute
        if let missed { fields["missed"] = missed }
        if let runs { fields["runs"] = runs }
        return fields
    }

    private var slots: RoutineSlots? {
        func value(_ key: String) -> Int? {
            guard let raw = extraConfig?[key] else { return nil }
            guard case .int(let n) = raw else { return -1 }
            return Int(n)
        }
        return RoutineSlots(timezone: timezone, weekdays: weekdays, hour: hour, minute: minute,
                            interval: value("interval_minutes"), end: value("end_minute"))
    }

    func validate() throws {
        guard slots != nil else { throw RoutineError.invalidDefinition }
        guard TimeZone.knownTimeZoneIdentifiers.contains(timezone) || timezone == "UTC",
            !weekdays.isEmpty, weekdays == Set(weekdays).sorted(),
            weekdays.allSatisfy({ (1...7).contains($0) }),
            (0...23).contains(hour), (0...59).contains(minute),
            (1...Int(Int32.max)).contains(runs ?? 1),
            ["catch_up_once", "skip", "catch_up_all"].contains(missed ?? "catch_up_once")
        else { throw RoutineError.invalidDefinition }
    }

    // Exclusive server cursor starts at approval. One occurrence per pass,
    // oldest first for catch-up-all. Never scan an unbounded outage.
    func due(after cursor: Date, now: Date) throws -> Date? {
        try validate()
        let policy = missed ?? "catch_up_once"
        guard cursor < now, let slot = slots?.occurrence(after: cursor, through: now,
            newest: policy != "catch_up_all") else { return nil }
        return policy == "skip" && now.timeIntervalSince(slot) >= 60 ? nil : slot
    }
}

// A trusted source must supply standard-workspace v6 editions with the
// current approval's durable cursor and an installation-bound restricted driver.
struct ScheduledRoutine: Sendable {
    let scope: RoutineAuthority
    let edition, inputs: Data
    let cursor: Date
    let driver: any ManualRoutineDriver

    func evaluate(now: Date, device: String, installation: String, pool: AgentCapacityPool) async throws {
        let plan = try RoutinePlan(edition: edition, scope: scope)
        guard device == plan.draft.device, installation == scope.installation,
            let schedule = plan.draft.schedule else { throw RoutineError.unsupportedAuthority }
        guard let slot = try schedule.due(after: cursor, now: now) else { return }
        // Independent of process, wake time, startEvent, grant and delivery attempts.
        let identity = [scope.origin, scope.service, scope.workspace, scope.app, scope.channel,
                        scope.routine, scope.edition, "schedule", String(Int64(slot.timeIntervalSince1970))]
        let occurrence = try routineOccurrence(identity)
        let engine = ManualRoutine(pool: pool, driver: driver, scope: scope, localDevice: device)
        _ = try await engine.run(edition: edition, occurrence: occurrence,
                                 inputs: inputs, scheduledAt: slot)
    }
}

protocol RoutineScheduleSource: Sendable {
    var installation: String { get }
    func current(device: String) async throws -> [ScheduledRoutine]
    func recordFailure(_ error: Error, scope: RoutineAuthority?) async
}

extension LocalAgentRegistry {
    // Continuous sleep resumes after machine sleep. Re-read on every pass
    // including reconnect. No local cursor or fallback to another machine.
    func scheduleLoop(source: any RoutineScheduleSource) async {
        let device = deviceIdentity().deviceId
        // A slow worker must not hold the clock for unrelated Routines.
        await withDiscardingTaskGroup { group in
            while !Task.isCancelled {
                do {
                    let records = try await source.current(device: device)
                    for record in records {
                        group.addTask { [capacity] in
                            do {
                                try await record.evaluate(now: Date(), device: device,
                                    installation: source.installation, pool: capacity)
                            } catch { await source.recordFailure(error, scope: record.scope) }
                        }
                    }
                } catch { await source.recordFailure(error, scope: nil) }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }
}

func routineOccurrence(_ identity: [String]) throws -> String {
    var bytes = Array(SHA256.hash(data: Data(try routineJSON(identity).utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0f) | 0x80 // UUIDv8
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    let occurrence = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    return occurrence.uuidString.lowercased()
}

public enum RoutineWake {
    public static func due(config: Data, cursor: Date, now: Date) throws -> Date? {
        let schedule = try JSONDecoder().decode(RoutineSchedule.self, from: config)
        try schedule.validate()
        return try schedule.due(after: cursor, now: now)
    }

    public static func source(origin: String, service: String, workspace: String, app: String,
                              channel: String, routine: String, version: String, slot: Date) throws -> String {
        try routineOccurrence([origin, service, workspace, app, channel, routine, version, "schedule",
                               String(Int64(slot.timeIntervalSince1970))])
    }
}

// A separate explicit opt-in, independent of the desktop's unlocked-session watches.
// Only approved snapshots and the last completed slot are cached. The normal
// ledger still verifies binding, grant, decision and startEvent on every execution.
struct HostSchedule: Codable, Sendable {
    let request: RoutineLaunch
    var cursor: Date
    var failure: UInt8?
    // Written only by the local migration after explicit consent and draining
    // legacy claims. Never infer opt-in from an incoming declaration.
    var localPreviousVersion: Int? = nil

    static func key(origin: String, service: String, workspace: String, app: String, owner: String,
                    channel: String, edition: String, digest: String) throws -> String {
        SHA256Hex.of(Data(try routineJSON([origin, service, workspace, app, owner, channel, edition, digest]).utf8))
    }

    var key: String {
        get throws {
            let s = request.scope
            return try Self.key(origin: s.origin, service: s.service, workspace: s.workspace, app: s.app,
                owner: s.owner, channel: s.channel, edition: s.edition, digest: s.snapshot)
        }
    }

    static func load(_ store: LocalAgentSecretStore) throws -> [String: Self] {
        guard let bytes = try store.read(service: LocalAgentHostEngine.receiptService, account: "routine-schedules-v1")
        else { return [:] }
        return try JSONDecoder().decode([String: Self].self, from: bytes)
    }

    static func save(_ entries: [String: Self], to store: LocalAgentSecretStore) throws {
        try store.upsert(service: LocalAgentHostEngine.receiptService, account: "routine-schedules-v1",
                         data: JSONEncoder().encode(entries))
    }
}

// Retry delays never occupy a worker. Rotate even when successful
// catch-up-all schedules have another due occurrence on every pass.
struct HostScheduleDispatch {
    private var last: String?
    private var retryAfter: [String: ContinuousClock.Instant] = [:]

    mutating func failed(_ key: String, now: ContinuousClock.Instant = .now) {
        retryAfter[key] = now.advanced(by: .seconds(45))
    }

    mutating func forget(_ key: String) { retryAfter[key] = nil }

    mutating func select(keys: [String], active: Set<String>, now: ContinuousClock.Instant = .now,
                         due: (String) -> Date?) -> [(String, Date)] {
        retryAfter = retryAfter.filter { $0.value > now }
        let sorted = keys.sorted()
        let pivot = sorted.firstIndex { $0 > (last ?? "") } ?? sorted.startIndex
        var slots: [(String, Date)] = []
        for key in sorted[pivot...] + sorted[..<pivot] {
            guard slots.count + active.count < 8 else { break }
            guard retryAfter[key] == nil, !active.contains(key), let slot = due(key) else { continue }
            slots.append((key, slot))
            last = key
        }
        return slots
    }
}

extension LocalAgentRegistry {
    // Forget future slots without cancelling a task that may already hold a claim.
    func retireSchedule(key: String, scope: RoutineAuthority, state: String) throws {
        guard state == "archived" else { return }
        var entries = try HostSchedule.load(secretStore)
        guard entries[key]?.request.scope == scope else { return }
        entries[key] = nil
        try HostSchedule.save(entries, to: secretStore)
        scheduleDispatch.forget(key)
    }

    func updateSchedule(key: String, enable: Bool?, request: RoutineLaunch?) throws -> Data {
        var entries = try HostSchedule.load(secretStore)
        if let enable {
            if enable {
                guard let request, request.trigger == "manual", request.inputs == Data("{}".utf8),
                      request.scope.suite == RoutineMachine.suite,
                      try request.validate().draft.schedule != nil, try request.validate().draft.inputs.isEmpty else { throw RoutineError.invalidDefinition }
                guard try !HostSchedule.fenced(request.scope, store: secretStore) else { throw ScheduleRecovery.fenced }
                _ = try request.graph()
                let entry = HostSchedule(request: request, cursor: Date())
                guard try entry.key == key else { throw RoutineError.unsupportedAuthority }
                if entries[key] == nil { entries[key] = entry }
            } else {
                entries[key] = nil
            }
            try HostSchedule.save(entries, to: secretStore)
            if !enable {
                scheduleDispatch.forget(key)
                scheduleRuns.removeValue(forKey: key)?.cancel()
            }
        }
        if entries[key]?.localPreviousVersion != nil, entries[key]?.failure == nil { return Data([5]) }
        return Data([entries[key] == nil ? 0 : entries[key]?.failure ?? 1])
    }

    func runHostSchedules() async {
        let refresh = Task {
            while !Task.isCancelled {
                if let known = try? HostSchedule.load(secretStore) {
                    for (key, entry) in known where entry.localPreviousVersion != nil && scheduleRuns[key] == nil {
                        try? await refreshLocalSchedule(key: key, entry: entry)
                    }
                }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
        defer { refresh.cancel() }
        while !Task.isCancelled {
            if let entries = try? HostSchedule.load(secretStore) {
                let now = Date()
                let slots = scheduleDispatch.select(keys: Array(entries.keys), active: Set(scheduleRuns.keys)) { key in
                    guard let entry = entries[key], (try? entry.key) == key,
                          let schedule = try? entry.request.validate().draft.schedule else { return nil }
                    return try? schedule.due(after: entry.cursor, now: now)
                }
                for (key, slot) in slots {
                    guard let entry = entries[key] else { continue }
                    scheduleRuns[key] = Task {
                        defer { if !Task.isCancelled { scheduleRuns[key] = nil } }
                        do {
                            var launch = entry.request
                            let s = launch.scope
                            launch.trigger = "schedule"
                            launch.slot = slot
                            launch.source = try RoutineWake.source(origin: s.origin, service: s.service,
                                workspace: s.workspace, app: s.app, channel: s.channel, routine: s.routine,
                                version: s.edition, slot: slot)
                            try Task.checkCancellation()
                            var paused = false
                            do {
                                if let previous = entry.localPreviousVersion {
                                    let store = secretStore
                                    _ = try await executeLocalRoutine(launch, previousVersion: previous) {
                                        guard try HostSchedule.fenced(s, store: store) else { return false }
                                        let entries = try HostSchedule.load(store)
                                        let matches = entries.filter {
                                            let other = $0.value.request.scope
                                            return other.origin == s.origin && other.workspace == s.workspace &&
                                                other.app == s.app && other.routine == s.routine
                                        }
                                        return matches.count == 1 && matches[key]?.request.scope == s &&
                                            matches[key]?.localPreviousVersion == previous
                                    }
                                } else {
                                    _ = try await executeRoutine(launch, pipe: nil)
                                }
                            }
                            catch ScheduleRecovery.completed { /* immutable receipt verified */ }
                            catch ScheduleRecovery.alreadyStarted { /* never replay an interrupted slot */ }
                            catch ScheduleRecovery.paused { paused = true /* skip, never catch up later */ }
                            try Task.checkCancellation()
                            var latest = try HostSchedule.load(secretStore)
                            guard latest[key]?.cursor == entry.cursor else { return }
                            latest[key]?.cursor = slot
                            latest[key]?.failure = paused ? 4 : nil
                            try HostSchedule.save(latest, to: secretStore)
                        } catch {
                            // Preserve the cursor. Recheck the same occurrence after reconnect,
                            // but never take over a claim, including one from an earlier boot.
                            guard !Task.isCancelled else { return }
                            let failure: UInt8 = error as? ScheduleRecovery == .fenced ? 3 : 2
                            if var latest = try? HostSchedule.load(secretStore),
                               latest[key]?.cursor == entry.cursor, latest[key]?.failure != failure {
                                latest[key]?.failure = failure
                                try? HostSchedule.save(latest, to: secretStore)
                            }
                            scheduleDispatch.failed(key)
                        }
                    }
                }
            }
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
        }
    }
}
