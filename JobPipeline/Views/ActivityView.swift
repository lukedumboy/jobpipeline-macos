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
        Group {
            if project.applications.isEmpty && project.events.isEmpty {
                ContentUnavailableView(
                    "activity.empty",
                    systemImage: "waveform",
                    description: Text("activity.empty.description")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                activityList
            }
        }
        .navigationTitle(ProjectPage.activity.title)
    }

    private var activityList: some View {
        List(days) { day in
            Section(DateOnly.display(day.dateString)) {
                Text(String(localized: "activity.day.counts", defaultValue: "Applications: \(day.applications.count) · Events: \(day.events.count)"))
                    .foregroundStyle(.secondary)
                if day.applications.isEmpty && day.events.isEmpty {
                    Text("activity.day.empty").foregroundStyle(.secondary)
                } else {
                    if !day.applications.isEmpty {
                        Section("page.applications") {
                            ForEach(day.applications) { application in
                                VStack(alignment: .leading) {
                                    Text(application.company)
                                    Text(application.role).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if !day.events.isEmpty {
                        Section("page.events") {
                            ForEach(day.events) { event in
                                let application = byApplicationID[event.applicationID]
                                VStack(alignment: .leading) {
                                    Text(application.map { "\($0.company)｜\($0.role)" } ?? String(localized: "event.applicationMissing"))
                                    Text(event.type).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
