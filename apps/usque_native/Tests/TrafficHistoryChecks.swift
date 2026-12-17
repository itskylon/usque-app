import Foundation

@MainActor func checkTrafficHistory() throws {
    func check(_ ok: Bool, line: Int = #line) throws {
        guard ok else { throw EngineError.rejected("TRAFFIC_CHECK_LINE_\(line)") }
    }

    var local = Calendar(identifier: .gregorian)
    local.timeZone = TimeZone(identifier: "Asia/Kathmandu")!
    let now = local.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 17))!
    let midnight = Int(local.startOfDay(for: now).timeIntervalSince1970)
    func bucket(_ offset: Int, _ down: Int = 0, _ up: Int = 0, partial: Bool = false) -> Wire {
        Wire().setting(1, midnight + offset).setting(2, down).setting(3, up).setting(4, partial ? 1 : 0)
    }
    func read(_ payload: Wire, _ period: TrafficPeriod) throws -> TrafficReport {
        try TrafficReport(payload, profile: "one", period: period, calendar: local, now: now)
    }
    let empty = Wire().setting(1, "one").setting(5, 900)
    let cleared = try read(empty, .month)
    try check(cleared.bytes == nil && cleared.dailyAverage == nil && cleared.firstObserved == nil)
    let history = empty.setting(3, midnight - 7 * 86400).setting(6, Int(now.timeIntervalSince1970))
        .appending(2, bucket(-7 * 86400, 7, 7))   // outside the seven calendar days
        .appending(2, bucket(-6 * 86400, 10, 20))
        .appending(2, bucket(-3 * 86400, 40, 50)) // previous month
        .appending(2, bucket(-2 * 86400, partial: true))
        .appending(2, bucket(-900, 60, 70))
        .appending(2, bucket(0, 0, 0))           // a true observed zero
        .appending(2, bucket(3600, 80, 90))
        .appending(2, bucket(4500, 100, 110, partial: true))
    let day = try read(history, .today)
    try check(day.columns.count == 24 && day.bytes == TrafficBytes(down: 180, up: 200))
    try check(day.dailyAverage == 380 && day.partial && !day.degraded)
    try check(day.columns[0].bytes?.total == 0 && day.columns[1].bytes?.total == 380)
    try check(day.columns[2].bytes == nil)
    let week = try read(history, .week)
    try check(week.columns.count == 42 && week.bytes?.total == 630 && week.dailyAverage == 157)
    try check(week.columns[0].bytes?.total == 30 && week.columns[36].bytes?.total == 380)
    let month = try read(history.setting(4, 1), .month)
    try check(month.columns.count == 3 && month.bytes?.total == 510 && month.dailyAverage == 255)
    try check(month.columns[0].partial && month.columns[0].bytes == nil && month.degraded)
    let yesterday = empty.setting(3, midnight - 900).setting(6, midnight - 5).appending(2, bucket(-900, 1, 2))
    try check(try read(yesterday, .today).bytes == nil)
    try check(try read(yesterday, .week).bytes?.total == 3)

    for invalid in [history.setting(1, "two"), history.setting(5, 0), history.appending(2, bucket(0)),
                    history.appending(2, bucket(1)), history.appending(2, bucket(900, -1, 1)),
                    history.appending(2, bucket(900, Int.max, 1)), history.appending(2, bucket(900, Int.max))] {
        do { _ = try read(invalid, .week); try check(false) }
        catch EngineError.invalidResponse { }
    }

    local.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    for (month, day, hours) in [(3, 8, 23), (11, 1, 25)] {
        let date = local.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!
        let today = TrafficPeriod.today.intervals(at: date, calendar: local)
        let week = TrafficPeriod.week.intervals(at: date, calendar: local)
        try check(today.count == hours && week.count == 42)
        try check(week.suffix(6).reduce(0) { $0 + $1.duration } == Double(hours * 3600))
        try check(zip(week, week.dropFirst()).allSatisfy { $0.end == $1.start })
    }
    print("PASS traffic history totals, local calendar, DST, gaps, invalid counters and account isolation")
}
