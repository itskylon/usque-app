import Foundation

enum TrafficPeriod: CaseIterable {
    case session, today, week, month

    var title: String {
        switch self {
        case .session: return L("本次")
        case .today: return L("今天")
        case .week: return L("近 7 天")
        case .month: return L("本月")
        }
    }

    func start(at date: Date, calendar: Calendar) -> Date {
        let today = calendar.startOfDay(for: date)
        switch self {
        case .session, .today: return today
        case .week: return calendar.date(byAdding: .day, value: -6, to: today) ?? today
        case .month: return calendar.dateInterval(of: .month, for: date)?.start ?? today
        }
    }

    // The chart groups 4-hour columns by local day for the weekly view. Advance
    // by actual hours within Today so the repeated hour at a DST change survives.
    func intervals(at date: Date, calendar: Calendar) -> [DateInterval] {
        let start = start(at: date, calendar: calendar)
        guard self != .session, let today = calendar.dateInterval(of: .day, for: date) else { return [] }
        var cursor = start
        var intervals = [DateInterval]()
        while cursor < today.end, let day = calendar.dateInterval(of: .day, for: cursor) {
            var end = day.end
            switch self {
            case .today:
                end = min(day.end, cursor.addingTimeInterval(3600))
            case .week:
                let next = (calendar.component(.hour, from: cursor) / 4 + 1) * 4
                if next < 24, let time = calendar.date(bySettingHour: next, minute: 0, second: 0, of: cursor) {
                    end = min(day.end, time)
                }
            case .month, .session: break
            }
            guard end > cursor else { break }
            intervals.append(DateInterval(start: cursor, end: end))
            cursor = end
        }
        return intervals
    }
}

struct TrafficBytes: Equatable {
    let down: Int
    let up: Int
    var total: Int { down + up }

    init?(down: Int, up: Int) {
        guard down >= 0, up >= 0, down <= Int.max - up else { return nil }
        self.down = down
        self.up = up
    }

    func adding(_ other: TrafficBytes?) throws -> TrafficBytes {
        guard let other else { return self }
        guard total <= Int.max - other.total,
              let sum = TrafficBytes(down: down + other.down, up: up + other.up) else {
            throw EngineError.invalidResponse
        }
        return sum
    }
}

struct TrafficColumn {
    let interval: DateInterval
    var bytes: TrafficBytes?
    var partial = false
}

struct TrafficReport {
    let period: TrafficPeriod
    let columns: [TrafficColumn]
    let bytes: TrafficBytes?
    let dailyAverage: Int?
    let firstObserved: Date?
    let degraded: Bool
    var partial: Bool { columns.contains(where: \.partial) }

    // Decoding and grouping run off the main actor. No graph is reconstructed
    // from instantaneous rates or carried from one account to another.
    static func load(engine: Engine, profile: String, period: TrafficPeriod, clear: Bool = false) async throws -> Self {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date()
        let start = period.start(at: now, calendar: calendar)
        let request = Wire().setting(1, profile).setting(2, clear ? 1 : 0).setting(3, Int(start.timeIntervalSince1970))
        let response = try await engine.call(55, request)
        try Task.checkCancellation()
        guard let payload = response.message(31) else { throw EngineError.invalidResponse }
        return try Self(payload, profile: profile, period: period, calendar: calendar, now: now)
    }

    init(_ payload: Wire, profile: String, period: TrafficPeriod, calendar: Calendar, now: Date) throws {
        let first = payload.int(3), sampled = payload.int(6)
        guard !profile.isEmpty, payload.string(1) == profile, payload.int(5) == 900,
              sampled >= 0, sampled < 253_402_300_800, first >= 0, first <= sampled,
              period != .session else { throw EngineError.invalidResponse }
        self.period = period
        firstObserved = first > 0 ? Date(timeIntervalSince1970: Double(first)) : nil
        degraded = payload.int(4) != 0
        var columns = period.intervals(at: now, calendar: calendar).map { TrafficColumn(interval: $0) }
        guard !columns.isEmpty else { throw EngineError.invalidResponse }
        var days = Set<Date>(), seen = Set<Int>()
        var sum: TrafficBytes?
        for item in payload.messages(2) {
            let stamp = item.int(1)
            guard stamp > 0, stamp <= sampled, stamp % 900 == 0, seen.insert(stamp).inserted,
                  let amount = TrafficBytes(down: item.int(2), up: item.int(3)) else {
                throw EngineError.invalidResponse
            }
            let time = Date(timeIntervalSince1970: Double(stamp))
            guard let index = columns.lastIndex(where: { $0.interval.start <= time && time < $0.interval.end }) else { continue }
            if item.int(4) != 0 {
                columns[index].partial = true
                if amount.total == 0 { continue }
            }
            columns[index].bytes = try amount.adding(columns[index].bytes)
            sum = try amount.adding(sum)
            days.insert(calendar.startOfDay(for: time))
        }
        self.columns = columns
        bytes = sum
        dailyAverage = sum.map { $0.total / days.count }
    }
}
