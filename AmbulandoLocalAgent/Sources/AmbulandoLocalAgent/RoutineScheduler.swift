import CryptoKit
import Foundation

struct RoutineSchedule: Codable, Sendable {
    let timezone: String
    let weekdays: [Int] // ISO Monday = 1
    let hour, minute: Int
    var missed: String?
    var runs: Int?

    func validate() throws {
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
        guard cursor < now, let zone = TimeZone(identifier: timezone) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let policy = missed ?? "catch_up_once"
        let forward = policy == "catch_up_all"
        let start = calendar.startOfDay(for: forward ? cursor : now)
        for offset in 0...14 {
            guard let day = calendar.date(byAdding: .day, value: forward ? offset : -offset, to: start),
                weekdays.contains((calendar.component(.weekday, from: day) + 5) % 7 + 1),
                let slot = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day,
                                         matchingPolicy: .strict, repeatedTimePolicy: .first),
                calendar.isDate(slot, inSameDayAs: day), slot > cursor, slot <= now
            else { continue }
            return policy == "skip" && now.timeIntervalSince(slot) >= 60 ? nil : slot
        }
        return nil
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
        // Independent of process, wake time, lease, grant and delivery attempts.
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
