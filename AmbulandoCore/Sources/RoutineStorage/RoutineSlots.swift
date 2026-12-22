import Foundation

/// Local wall-clock minutes. Restart at the selected start each day.
/// Skip nonexistent times and use only the first occurrence of repeated times.
public struct RoutineSlots: Sendable {
    private let calendar: Calendar
    private let weekdays: Set<Int>
    private let minutes: [Int]

    public init?(timezone: String, weekdays: [Int], hour: Int, minute: Int,
                 interval: Int?, end: Int?) {
        guard let zone = TimeZone(identifier: timezone),
              !weekdays.isEmpty, weekdays.allSatisfy({ (1...7).contains($0) }),
              (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        self.calendar = calendar
        self.weekdays = Set(weekdays)
        let start = hour * 60 + minute
        if let interval {
            guard (15...1439).contains(interval), (end ?? 1440) > start,
                  (end ?? 1439) < 1440 else { return nil }
            minutes = Array(stride(from: start, through: end ?? 1439, by: interval))
        } else {
            guard end == nil else { return nil }
            minutes = [start]
        }
    }

    public func occurrence(after cursor: Date, through now: Date? = nil, newest: Bool = false) -> Date? {
        let start = calendar.startOfDay(for: newest ? now ?? cursor : cursor)
        for offset in 0...14 {
            guard let day = calendar.date(byAdding: .day, value: newest ? -offset : offset, to: start),
                  weekdays.contains((calendar.component(.weekday, from: day) + 5) % 7 + 1)
            else { continue }
            for value in newest ? Array(minutes.reversed()) : minutes {
                guard let slot = calendar.date(bySettingHour: value / 60, minute: value % 60,
                    second: 0, of: day, matchingPolicy: .strict, repeatedTimePolicy: .first),
                    calendar.isDate(slot, inSameDayAs: day), slot > cursor,
                    slot <= (now ?? .distantFuture) else { continue }
                return slot
            }
        }
        return nil
    }
}
