import Foundation

struct DailyProgress: Identifiable, Hashable {
    let date: Date
    let dateString: String
    let applicationCount: Int
    let eventCount: Int

    var id: String { dateString }
}

struct ActivityDay: Identifiable, Hashable {
    let date: Date
    let dateString: String
    let applications: [JobApplication]
    let events: [JobEvent]

    var id: String { dateString }
}

struct PipelineMetrics {
    let applications: [JobApplication]
    let events: [JobEvent]
    let now: Date

    private static let activeStatuses: Set<String> = ["applied", "active", "offer"]
    private static let endedStatuses: Set<String> = ["rejected", "withdrawn"]

    var totalApplications: Int { applications.count }
    var activeApplications: Int { applications.count { Self.activeStatuses.contains($0.status) } }
    var endedApplications: Int { applications.count { Self.endedStatuses.contains($0.status) } }

    var todayString: String { DateOnly.string(from: now) }
    var weekStartString: String { DateOnly.string(from: DateOnly.weekStart(containing: now)) }
    var todayApplications: Int { applications.count { $0.appliedDate == todayString } }
    var todayEvents: Int { events.count { $0.date == todayString } }
    var weekApplications: Int {
        applications.count { application in
            guard let date = application.appliedDate else { return false }
            return date >= weekStartString && date <= todayString
        }
    }

    func dailyProgress(days: Int = 14) -> [DailyProgress] {
        let applicationCounts = Dictionary(grouping: applications.compactMap { application -> String? in
            application.appliedDate
        }, by: { $0 }).mapValues(\.count)
        let eventCounts = Dictionary(grouping: events, by: \.date).mapValues(\.count)
        return DateOnly.daysEndingToday(count: days, now: now).map { date in
            let key = DateOnly.string(from: date)
            return DailyProgress(
                date: date,
                dateString: key,
                applicationCount: applicationCounts[key, default: 0],
                eventCount: eventCounts[key, default: 0]
            )
        }
    }

    func activity(days: Int = 14) -> [ActivityDay] {
        let datedApplications = applications.compactMap { application -> (date: String, application: JobApplication, lastUpdated: String, id: String)? in
            guard let date = application.appliedDate else { return nil }
            return (date, application, application.lastUpdated ?? "", application.id)
        }
        let applicationsByDate = Dictionary(grouping: datedApplications, by: \.date).mapValues { records in
            records.sorted {
                if $0.lastUpdated != $1.lastUpdated { return $0.lastUpdated > $1.lastUpdated }
                return $0.id < $1.id
            }
            .map(\.application)
        }
        let eventsByDate = Dictionary(grouping: events, by: \.date).mapValues { $0.sorted(by: Self.eventOrder) }

        return DateOnly.daysEndingToday(count: days, now: now).reversed().map { date in
            let key = DateOnly.string(from: date)
            return ActivityDay(
                date: date,
                dateString: key,
                applications: applicationsByDate[key, default: []],
                events: eventsByDate[key, default: []]
            )
        }
    }

    func distribution<Value: Hashable>(for values: [Value]) -> [(value: Value, count: Int)] {
        Dictionary(grouping: values, by: { $0 }).map { (value: $0.key, count: $0.value.count) }
            .sorted { String(describing: $0.value) < String(describing: $1.value) }
    }

    var priorityDistribution: [(value: String, count: Int)] { distribution(for: applications.map(\.priority)) }
    var statusDistribution: [(value: String, count: Int)] { distribution(for: applications.map(\.status)) }
    var stageDistribution: [(value: String, count: Int)] {
        distribution(for: applications.compactMap(\.stage).filter { !$0.isEmpty })
    }

    nonisolated static func eventOrder(_ lhs: JobEvent, _ rhs: JobEvent) -> Bool {
        if lhs.date != rhs.date { return lhs.date > rhs.date }
        return lhs.id > rhs.id
    }
}
