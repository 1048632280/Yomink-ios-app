import Foundation

struct ReadingTimeEntry: Equatable, Sendable {
    let bookID: UUID
    let day: Int
    let seconds: TimeInterval
}

/// 按阅读时的本地公历日归档，避免跨时区后把往日时长重新分配到别的日期。
enum ReadingDay {
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = .current
        calendar.timeZone = .current
        calendar.firstWeekday = 2
        return calendar
    }

    static func key(_ date: Date, in calendar: Calendar) -> Int {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return (parts.year ?? 0) * 10000 + (parts.month ?? 0) * 100 + (parts.day ?? 0)
    }
}

struct ReadingStatistics: Sendable {
    struct RankedBook: Identifiable, Sendable {
        let id: UUID
        let title: String
        let seconds: TimeInterval
    }

    struct Day: Identifiable, Sendable {
        let id: Int
        let date: Date
        let seconds: TimeInterval
    }

    struct Month {
        let start: Date
        let leadingSpaces: Int
        let days: [Day]
        let canGoBack: Bool
        let canGoForward: Bool
    }

    private let daily: [Int: TimeInterval]
    private let firstDay: Int
    let calendar: Calendar
    let todayStart: Date
    let today: TimeInterval
    let week: TimeInterval
    let month: TimeInterval
    let total: TimeInterval
    let dayCount: Int
    let ranking: [RankedBook]

    init(daily: [Int: TimeInterval], ranking: [RankedBook], now: Date = Date(), calendar: Calendar = ReadingDay.calendar) {
        let current = ReadingDay.key(now, in: calendar)
        self.daily = daily
        self.calendar = calendar
        firstDay = daily.keys.min() ?? current
        todayStart = calendar.startOfDay(for: now)
        let start = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? now
        let monday = ReadingDay.key(start, in: calendar)
        today = daily[current] ?? 0
        week = daily.reduce(0) { $0 + ((monday...current).contains($1.key) ? $1.value : 0) }
        month = daily.reduce(0) { $0 + ($1.key / 100 == current / 100 && $1.key <= current ? $1.value : 0) }
        total = daily.values.reduce(0, +)
        dayCount = daily.count
        self.ranking = ranking
    }

    func recentDays(_ count: Int) -> [Day] {
        days(from: todayStart, offsets: (1 - count)..<1)
    }

    // 只生成当前展示的月份。进入新月时固定从月初偏移，避免 31 日跳过短月。
    func month(offset: Int) -> Month? {
        guard let current = calendar.dateInterval(of: .month, for: todayStart)?.start,
              let start = calendar.date(byAdding: .month, value: offset, to: current),
              let range = calendar.range(of: .day, in: .month, for: start) else { return nil }
        let weekday = calendar.component(.weekday, from: start)
        return Month(
            start: start,
            leadingSpaces: (weekday - calendar.firstWeekday + 7) % 7,
            days: days(from: start, offsets: 0..<range.count),
            canGoBack: firstDay < ReadingDay.key(start, in: calendar),
            canGoForward: offset < 0
        )
    }

    private func days(from start: Date, offsets: Range<Int>) -> [Day] {
        offsets.compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset, to: start) else { return nil }
            let key = ReadingDay.key(date, in: calendar)
            return Day(id: key, date: date, seconds: daily[key] ?? 0)
        }
    }
}

/// 只用单调时钟计算经过时间。墙上时间只决定本次结算从哪一天开始，不参与时长相减。
struct ReadingClock {
    enum Mode { case paused, manual, automatic }
    struct Instant {
        let date: Date
        let uptime: TimeInterval

        static var now: Self { Self(date: Date(), uptime: ProcessInfo.processInfo.systemUptime) }
    }

    static let idleLimit: TimeInterval = 300
    let bookID: UUID
    private(set) var mode: Mode = .paused
    private var start: Instant?
    private var lastActivity: TimeInterval = 0
    var isCounting: Bool { start != nil }

    init(bookID: UUID) { self.bookID = bookID }

    mutating func change(to next: Mode, at now: Instant, calendar: Calendar = ReadingDay.calendar) -> [ReadingTimeEntry] {
        guard mode != next else { return [] }
        let entries = checkpoint(at: now, calendar: calendar)
        mode = next
        start = next == .paused ? nil : now
        lastActivity = now.uptime
        return entries
    }

    mutating func interact(at now: Instant, calendar: Calendar = ReadingDay.calendar) -> [ReadingTimeEntry] {
        guard mode == .manual else { return [] }
        // 如果超时后首次操作先于下一次保存到来，先结算旧段，绝不补计空闲间隔。
        let expired = now.uptime >= lastActivity + Self.idleLimit
        let entries = expired ? checkpoint(at: now, calendar: calendar) : []
        if start == nil { start = now }
        lastActivity = now.uptime
        return entries
    }

    mutating func checkpoint(at now: Instant, calendar: Calendar = ReadingDay.calendar) -> [ReadingTimeEntry] {
        guard let beginning = start else { return [] }
        let deadline = mode == .automatic ? TimeInterval.infinity : lastActivity + Self.idleLimit
        start = now.uptime >= deadline ? nil : now
        var remaining = min(now.uptime, deadline) - beginning.uptime
        var cursor = beginning.date
        var entries: [ReadingTimeEntry] = []
        while remaining > 0 {
            // 用自然日边界拆分，夏令时切换日也不假设固定的 24 小时。
            guard let boundary = calendar.dateInterval(of: .day, for: cursor)?.end, boundary > cursor else { break }
            let duration = min(remaining, boundary.timeIntervalSince(cursor))
            entries.append(ReadingTimeEntry(bookID: bookID, day: ReadingDay.key(cursor, in: calendar), seconds: duration))
            remaining -= duration
            cursor = boundary
        }
        return entries
    }
}
