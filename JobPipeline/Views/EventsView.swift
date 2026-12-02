import SwiftUI

struct EventsView: View {
    let events: [JobEvent]
    let applications: [JobApplication]
    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool
    @State private var typeFilter: String?

    private var byApplicationID: [String: JobApplication] { Dictionary(uniqueKeysWithValues: applications.map { ($0.id, $0) }) }
    private var types: [String] { Array(Set(events.map(\.type))).sorted() }
    private var filteredEvents: [JobEvent] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return events.filter { event in
            let application = byApplicationID[event.applicationID]
            let fields = [application?.company, application?.role, event.type, event.detail].compactMap { $0 }
            return (query.isEmpty || fields.contains { $0.localizedCaseInsensitiveContains(query) }) &&
                (typeFilter == nil || event.type == typeFilter)
        }.sorted(by: PipelineMetrics.eventOrder)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("events.type", selection: $typeFilter) {
                    Text("events.allTypes").tag(String?.none)
                    ForEach(types, id: \.self) { Text($0).tag(Optional($0)) }
                }.frame(maxWidth: 220)
                Spacer()
            }
            .padding(12)
            if events.isEmpty {
                ContentUnavailableView("events.empty", systemImage: "calendar")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredEvents.isEmpty {
                ContentUnavailableView("events.empty.filtered", systemImage: "calendar.badge.exclamationmark")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredEvents) { event in
                    let application = byApplicationID[event.applicationID]
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(DateOnly.display(event.date)).foregroundStyle(.secondary)
                            Text(event.type).fontWeight(.medium)
                            Spacer()
                            Text(event.source).font(.caption).foregroundStyle(.secondary)
                        }
                        if let application {
                            Text(verbatim: "\(application.company)｜\(application.role)")
                        } else {
                            Label(String(localized: "event.applicationMissing.identifier", defaultValue: "Unknown Application · \(event.applicationID)"), systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                        if let detail = event.detail, !detail.isEmpty { Text(detail).foregroundStyle(.secondary) }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .searchable(text: $searchText, prompt: "events.search")
        .searchFocused($isSearchFocused)
        .focusedSceneValue(\.jobPipelineSearchFieldFocus, $isSearchFocused)
        .navigationTitle(ProjectPage.events.title)
    }
}
