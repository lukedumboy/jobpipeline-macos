import Charts
import SwiftUI

struct OverviewView: View {
    let project: JobProject
    let now: Date

    private var metrics: PipelineMetrics { PipelineMetrics(applications: project.applications, events: project.events, now: now) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Overview").font(.largeTitle).fontWeight(.bold)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 12)], spacing: 12) {
                    metric("总岗位数", metrics.totalApplications)
                    metric("活跃流程", metrics.activeApplications)
                    metric("已结束", metrics.endedApplications)
                    metric("今日投递", metrics.todayApplications)
                    metric("今日推进事件", metrics.todayEvents)
                    metric("本周投递", metrics.weekApplications)
                }
                GroupBox("Daily Progress · 最近 14 天") {
                    Chart {
                        ForEach(metrics.dailyProgress()) { day in
                            LineMark(x: .value("日期", day.date), y: .value("数量", day.applicationCount))
                                .foregroundStyle(by: .value("系列", "Applications"))
                                .symbol(by: .value("系列", "Applications"))
                            LineMark(x: .value("日期", day.date), y: .value("数量", day.eventCount))
                                .foregroundStyle(by: .value("系列", "Events"))
                                .symbol(by: .value("系列", "Events"))
                        }
                    }
                    .chartXAxis { AxisMarks(values: .stride(by: .day, count: 2)) }
                    .chartLegend(position: .bottom)
                    .frame(height: 260)
                    .padding(.top, 8)
                }
                HStack(alignment: .top, spacing: 16) {
                    DistributionView(title: "Priority Distribution", values: metrics.priorityDistribution)
                    DistributionView(title: "Status Distribution", values: metrics.statusDistribution)
                    DistributionView(title: "Stage Distribution", values: metrics.stageDistribution)
                }
            }
            .padding(24)
        }
        .navigationTitle("Overview")
    }

    private func metric(_ title: String, _ value: Int) -> some View {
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
    let title: String
    let values: [(value: String, count: Int)]

    var body: some View {
        GroupBox(title) {
            if values.isEmpty {
                Text("暂无数据").foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(values, id: \.value) { item in
                        HStack {
                            Text(item.value).lineLimit(1)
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
