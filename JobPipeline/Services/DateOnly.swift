import Foundation

enum DateOnly {
    static func date(from value: String) -> Date? {
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var components = DateComponents()
        components.calendar = calendar
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        return calendar.date(from: components)
    }

    static func string(from date: Date) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    static func display(_ value: String) -> String {
        guard let date = date(from: value), string(from: date) == value else { return value }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, calendar: calendar, timeZone: calendar.timeZone))
    }

    static func daysEndingToday(count: Int, now: Date = .now) -> [Date] {
        guard count > 0 else { return [] }
        let today = calendar.startOfDay(for: now)
        return (0 ..< count).compactMap { offset in
            calendar.date(byAdding: .day, value: offset - (count - 1), to: today)
        }
    }

    static func weekStart(containing date: Date = .now) -> Date {
        let day = calendar.startOfDay(for: date)
        let weekday = calendar.component(.weekday, from: day)
        let mondayOffset = (weekday + 5) % 7
        return calendar.date(byAdding: .day, value: -mondayOffset, to: day) ?? day
    }

    static var calendar: Calendar = {
        var value = Calendar.current
        value.timeZone = .current
        return value
    }()
}
