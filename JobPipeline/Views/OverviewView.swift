import Charts
import SwiftUI

struct OverviewView: View {
    let project: JobProject
    let now: Date

    private var metrics: PipelineMetrics { PipelineMetrics(applications: project.applications, events: project.events, now: now) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("page.overview").font(.largeTitle).fontWeight(.bold)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 12)], spacing: 12) {
                    metric("overview.totalApplications", metrics.totalApplications)
                    metric("overview.activeApplications", metrics.activeApplications)
                    metric("overview.closedApplications", metrics.endedApplications)
                    metric("overview.todayApplications", metrics.todayApplications)
                    metric("overview.todayEvents", metrics.todayEvents)
                    metric("overview.weekApplications", metrics.weekApplications)
                }
                GroupBox("overview.dailyProgress") {
                    Chart {
                        ForEach(metrics.dailyProgress()) { day in
                            LineMark(x: .value(String(localized: "field.date"), day.date), y: .value(String(localized: "overview.axis.count"), day.applicationCount))
                                .foregroundStyle(by: .value(String(localized: "overview.series"), String(localized: "page.applications")))
                                .symbol(by: .value(String(localized: "overview.series"), String(localized: "page.applications")))
                            LineMark(x: .value(String(localized: "field.date"), day.date), y: .value(String(localized: "overview.axis.count"), day.eventCount))
                                .foregroundStyle(by: .value(String(localized: "overview.series"), String(localized: "page.events")))
                                .symbol(by: .value(String(localized: "overview.series"), String(localized: "page.events")))
                        }
                    }
                    .chartXAxis { AxisMarks(values: .stride(by: .day, count: 2)) }
                    .chartLegend(position: .bottom)
                    .frame(height: 260)
                    .padding(.top, 8)
                }
                HStack(alignment: .top, spacing: 16) {
                    DistributionView(title: "overview.priorityDistribution", values: metrics.priorityDistribution, label: ApplicationDisplayLabel.priority)
                    DistributionView(title: "overview.statusDistribution", values: metrics.statusDistribution, label: ApplicationDisplayLabel.status)
                    DistributionView(title: "overview.stageDistribution", values: metrics.stageDistribution, label: ApplicationDisplayLabel.stage)
                }
            }
            .padding(24)
        }
        .navigationTitle(ProjectPage.overview.title)
    }

    private func metric(_ title: LocalizedStringKey, _ value: Int) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).foregroundStyle(.secondary)
                Text(value, format: .number).font(.title).fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct DistributionView: View {
    let title: LocalizedStringKey
    let values: [(value: String, count: Int)]
    let label: (String) -> String

    var body: some View {
        GroupBox(title) {
            if values.isEmpty {
                Text("overview.noDistribution").foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(values, id: \.value) { item in
                        HStack {
                            Text(label(item.value)).lineLimit(1)
                            Spacer()
                            Text(item.count, format: .number).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
