import SwiftUI

struct ActivityView: View {
    let project: JobProject
    let now: Date

    private var days: [ActivityDay] {
        PipelineMetrics(applications: project.applications, events: project.events, now: now).activity()
    }
    private var byApplicationID: [String: JobApplication] {
        Dictionary(uniqueKeysWithValues: project.applications.map { ($0.id, $0) })
    }

    var body: some View {
        List(days) { day in
            Section(day.dateString) {
                Text("投递：\(day.applications.count)　事件：\(day.events.count)")
                    .foregroundStyle(.secondary)
                if day.applications.isEmpty && day.events.isEmpty {
                    Text("无活动").foregroundStyle(.secondary)
                } else {
                    if !day.applications.isEmpty {
                        Section("Applications") {
                            ForEach(day.applications) { application in
                                VStack(alignment: .leading) {
                                    Text(application.company)
                                    Text(application.role).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if !day.events.isEmpty {
                        Section("Events") {
                            ForEach(day.events) { event in
                                let application = byApplicationID[event.applicationID]
                                VStack(alignment: .leading) {
                                    Text(application.map { "\($0.company)｜\($0.role)" } ?? "Unknown Application")
                                    Text(event.type).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Activity")
    }
}
