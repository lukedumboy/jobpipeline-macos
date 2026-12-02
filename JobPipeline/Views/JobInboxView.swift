import SwiftUI
import Combine

private enum InboxApplicationFilter: CaseIterable {
    case pending
    case dismissed
    case linked

    var displayName: String {
        switch self {
        case .pending: String(localized: "inbox.filter.pending")
        case .dismissed: String(localized: "inbox.filter.dismissed")
        case .linked: String(localized: "inbox.filter.linked")
        }
    }
}

private func applicationHistoryStageLabel(_ application: JobApplication) -> String {
    if let stage = application.stage, !stage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return ApplicationDisplayLabel.stage(stage)
    }
    return ApplicationDisplayLabel.status(application.status)
}

private enum InboxHistoryTagTone {
    case neutral
    case warning
    case danger

    var foreground: Color {
        switch self {
        case .neutral: .secondary
        case .warning: Color("WarningForeground")
        case .danger: Color("DangerForeground")
        }
    }

    var background: AnyShapeStyle {
        switch self {
        case .neutral: AnyShapeStyle(.quaternary)
        case .warning: AnyShapeStyle(Color("WarningBackground"))
        case .danger: AnyShapeStyle(Color("DangerBackground"))
        }
    }
}

private func historyTagTone(for value: String?) -> InboxHistoryTagTone {
    switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "rejected", "withdrawn": .danger
    case "paused": .warning
    default: .neutral
    }
}

private struct InboxHistoryTag: View {
    let text: Text
    let tone: InboxHistoryTagTone

    var body: some View {
        text
            .font(.caption)
            .fontWeight(.semibold)
            .foregroundStyle(tone.foreground)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tone.background, in: Capsule())
    }
}

private extension InboxHistoryPresentation {
    var title: LocalizedStringKey? {
        switch self {
        case .linked: "inbox.history.linked"
        case .sameJob: "inbox.history.sameJob"
        case .similar: "inbox.history.similar"
        case .missingLinkedApplication: "inbox.history.missingLink"
        case .noMatch, .notComputed: nil
        }
    }
}

struct JobInboxView: View {
    let projectURL: URL
    let items: [JobInboxItem]
    let applications: [JobApplication]
    @ObservedObject var store: ProjectStore
    @ObservedObject var historyCache: InboxHistoryCache
    let onOpenApplication: (JobApplication.ID) -> Void

    @State private var searchText = ""
    @State private var sourceFilter: InboxCaptureSource?
    @State private var applicationFilter: InboxApplicationFilter = .pending
    @State private var selection: JobInboxItem.ID?
    @State private var itemPendingDeletion: JobInboxItem?
    @State private var writeError: String?
    @FocusState private var isSearchFocused: Bool
    @FocusState private var isListFocused: Bool

    private var filteredItems: [JobInboxItem] {
        items.filter { item in
            let matchesSource = sourceFilter == nil || item.captureSource == sourceFilter
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            let matchesText = query.isEmpty || [item.role, item.company, item.salary ?? "", item.posting.job.description ?? ""]
                .joined(separator: "\n")
                .localizedCaseInsensitiveContains(query)
            return matchesSource && matchesApplicationFilter(item) && matchesText
        }
        .sorted {
            if $0.capturedAt != $1.capturedAt { return $0.capturedAt > $1.capturedAt }
            return $0.id < $1.id
        }
    }

    private func matchesApplicationFilter(_ item: JobInboxItem) -> Bool {
        let isLinkedToApplication = item.applicationID?.isEmpty == false
        return switch applicationFilter {
        case .pending: !isLinkedToApplication && item.collectionStatus != .dismissed
        case .dismissed: !isLinkedToApplication && item.collectionStatus == .dismissed
        case .linked: isLinkedToApplication
        }
    }

    private var selectedItem: JobInboxItem? {
        guard let selection else { return nil }
        return filteredItems.first(where: { $0.id == selection })
    }

    private var historyInputSnapshot: InboxHistoryInputSnapshot {
        .init(projectURL: projectURL, items: items, applications: applications)
    }

    private var selectFirstJobAction: JobListCommandAction? {
        guard !filteredItems.isEmpty else { return nil }
        return JobListCommandAction(page: .inbox) {
            guard let first = filteredItems.first else { return }
            selection = first.id
            isSearchFocused = false
            isListFocused = true
        }
    }

    var body: some View {
        PersistentSplitView(
            persistenceKey: "JobPipeline.Inbox.MasterDetail",
            masterMinimumWidth: 280,
            detailMinimumWidth: 420,
            defaultMasterFraction: 0.34
        ) {
            masterPane
        } detail: {
            detailPane
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .searchable(text: $searchText, prompt: "inbox.search")
        .searchFocused($isSearchFocused)
        .focusedSceneValue(\.jobPipelineSearchFieldFocus, $isSearchFocused)
        .focusedSceneValue(\.selectFirstJob, selectFirstJobAction)
        .navigationTitle(ProjectPage.inbox.title)
        .onAppear {
            clearInvalidSelection()
            updateHistory()
        }
        .onChange(of: historyInputSnapshot) { _, _ in updateHistory() }
        .onChange(of: filteredItems.map(\.id)) { _, _ in
            clearInvalidSelection()
            updateHistory()
        }
        .confirmationDialog("inbox.delete.title", isPresented: Binding(
            get: { itemPendingDeletion != nil },
            set: { if !$0 { itemPendingDeletion = nil } }
        )) {
            Button("action.delete", role: .destructive) { deletePendingItem() }
            Button("action.cancel", role: .cancel) { itemPendingDeletion = nil }
        } message: {
            Text("inbox.delete.message")
        }
        .alert("inbox.operation.failed", isPresented: Binding(
            get: { writeError != nil },
            set: { if !$0 { writeError = nil } }
        )) {
            Button("action.ok", role: .cancel) { writeError = nil }
        } message: {
            Text(writeError ?? String(localized: "error.unknown"))
        }
    }

    private var masterPane: some View {
        let currentCache = historyCache.isCurrent(historyInputSnapshot) ? historyCache : nil
        return VStack(spacing: 0) {
            filterBar
            Divider()

            if filteredItems.isEmpty {
                filteredListEmptyState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selection) {
                    ForEach(filteredItems) { item in
                        InboxRow(
                            item: item,
                            duplicateCount: currentCache?.duplicateCounts[item.id] ?? 0,
                            history: historyPresentation(for: item, currentCache: currentCache)
                        )
                            .tag(item.id)
                            .contextMenu {
                                Button {
                                    toggleInboxStatus(item)
                                } label: {
                                    Label(item.collectionStatus == .dismissed ? String(localized: "inbox.status.restore") : String(localized: "inbox.status.dismiss"), systemImage: item.collectionStatus == .dismissed ? "arrow.uturn.backward" : "eye.slash")
                                }
                                .disabled(store.writeAccess != .writable || item.applicationID != nil)
                                Button("action.delete", role: .destructive) { itemPendingDeletion = item }
                                    .disabled(store.writeAccess != .writable)
                            }
                    }
                }
                .listStyle(.sidebar)
                .focused($isListFocused)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var detailPane: some View {
        if let selectedItem {
            let currentCache = historyCache.isCurrent(historyInputSnapshot) ? historyCache : nil
            InboxDetail(
                item: selectedItem,
                duplicateCount: currentCache?.duplicateCounts[selectedItem.id] ?? 0,
                canDelete: store.writeAccess == .writable,
                history: historyPresentation(for: selectedItem, currentCache: currentCache),
                onOpenApplication: onOpenApplication,
                onToggleStatus: { toggleInboxStatus(selectedItem) },
                onDelete: { itemPendingDeletion = selectedItem }
            )
        } else if filteredItems.isEmpty {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("inbox.chooseJob", systemImage: "tray")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var filterBar: some View {
        HStack(spacing: 10) {
            Menu {
                Button("inbox.filter.allSources") { sourceFilter = nil }
                Divider()
                ForEach(InboxCaptureSource.allCases, id: \.self) { source in
                    Button {
                        sourceFilter = source
                    } label: {
                        if sourceFilter == source {
                            Label(source.displayName, systemImage: "checkmark")
                        } else {
                            Text(source.displayName)
                        }
                    }
                }
            } label: {
                Label(sourceFilter?.displayName ?? String(localized: "inbox.filter.allSources"), systemImage: "line.3.horizontal.decrease.circle")
            }
            .menuStyle(.borderlessButton)

            Menu {
                ForEach(InboxApplicationFilter.allCases, id: \.self) { filter in
                    Button {
                        applicationFilter = filter
                    } label: {
                        if applicationFilter == filter {
                            Label(filter.displayName, systemImage: "checkmark")
                        } else {
                            Text(filter.displayName)
                        }
                    }
                }
            } label: {
                Label(applicationFilter.displayName, systemImage: "tray.full")
            }
            .menuStyle(.borderlessButton)

            Spacer(minLength: 0)

            Text(String(localized: "inbox.resultCount", defaultValue: "\(filteredItems.count) results"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(12)
    }

    @ViewBuilder
    private var filteredListEmptyState: some View {
        if items.isEmpty {
            ContentUnavailableView("inbox.empty", systemImage: "tray", description: Text("inbox.empty.description"))
        } else if items.contains(where: matchesApplicationFilter) {
            ContentUnavailableView("inbox.empty.noResults", systemImage: "magnifyingglass", description: Text("inbox.empty.noResults.description"))
        } else {
            switch applicationFilter {
            case .pending:
                ContentUnavailableView("inbox.empty.pending", systemImage: "checkmark.circle", description: Text("inbox.empty.pending.description"))
            case .dismissed:
                ContentUnavailableView("inbox.empty.dismissed", systemImage: "eye.slash")
            case .linked:
                ContentUnavailableView("inbox.empty.linked", systemImage: "tray")
            }
        }
    }

    private func clearInvalidSelection() {
        guard selection != nil, selectedItem == nil else { return }
        selection = nil
    }

    private func toggleInboxStatus(_ item: JobInboxItem) {
        guard let revision = InboxRevision.value(for: item) else {
            writeError = String(localized: "inbox.error.revision")
            return
        }
        let target: InboxCollectionStatus = item.collectionStatus == .dismissed ? .collected : .dismissed
        do {
            _ = try store.updateInboxStatuses(request: .init(
                expectedProjectID: ProjectIdentity.identifier(for: projectURL),
                items: [.init(inboxID: item.id, expectedRevision: revision, collectionStatus: target)]
            ))
            if selection == item.id { selection = nil }
        } catch ProjectWriteError.staleApplication {
            writeError = String(localized: "inbox.error.changed")
        } catch {
            writeError = (error as? InboxWriteError)?.displayMessage ?? (error as? ProjectWriteError)?.displayMessage ?? error.localizedDescription
        }
    }

    private func deletePendingItem() {
        guard let item = itemPendingDeletion else { return }
        do {
            try store.deleteInboxItem(id: item.id)
            if selection == item.id { selection = nil }
        } catch {
            writeError = (error as? InboxWriteError)?.displayMessage ?? (error as? ProjectWriteError)?.displayMessage ?? error.localizedDescription
        }
        itemPendingDeletion = nil
    }

    private func updateHistory() {
        historyCache.update(historyInputSnapshot, matching: filteredItems)
    }

    private func historyPresentation(for item: JobInboxItem, currentCache: InboxHistoryCache?) -> InboxHistoryPresentation {
        let linkedApplication = item.applicationID.flatMap { id in
            if let currentCache { return currentCache.linkedApplication(id: id) }
            return applications.first { $0.id == id }
        }
        return InboxHistoryPresentation(applicationID: item.applicationID, linkedApplication: linkedApplication, match: currentCache?.matches[item.id])
    }
}

private struct InboxRow: View {
    let item: JobInboxItem
    let duplicateCount: Int
    let history: InboxHistoryPresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(item.role)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                if let title = history.title {
                    InboxHistoryTag(text: Text(title), tone: historyBadgeTone)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text(item.company)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let salary = item.salary, !salary.isEmpty {
                    Text(salary)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Text(InboxDateFormatting.localizedCaptureDate(item.capturedAt))
                    .lineLimit(1)
                    .foregroundStyle(.tertiary)
            }
            .font(.caption)

            HStack(spacing: 5) {
                Text(item.captureSource.displayName)
                Text("·")
                Text(item.collectionStatus.displayName)
                if duplicateCount > 1 {
                    Text("·")
                    Label(String(localized: "inbox.duplicate.count", defaultValue: "\(duplicateCount) matching source links"), systemImage: "link")
                }
            }
            .font(.caption2)
            .foregroundStyle(duplicateCount > 1 ? .secondary : .tertiary)
            .lineLimit(1)

        }
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var historyBadgeTone: InboxHistoryTagTone {
        switch history {
        case .similar, .missingLinkedApplication: .warning
        case .linked, .sameJob, .noMatch, .notComputed: .neutral
        }
    }
}

private struct InboxDetail: View {
    let item: JobInboxItem
    let duplicateCount: Int
    let canDelete: Bool
    let history: InboxHistoryPresentation
    let onOpenApplication: (JobApplication.ID) -> Void
    let onToggleStatus: () -> Void
    let onDelete: () -> Void

    private var recruiterText: String? {
        let values: [String] = [item.posting.recruiter.name, item.posting.recruiter.title, item.posting.recruiter.companyText]
            .compactMap { value -> String? in
                guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
                return value
            }
        return values.isEmpty ? nil : values.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 14)

            Divider()

            GeometryReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if let title = history.title {
                            historyMatchSection(title: title)
                        }
                        jobDescription
                        supportingInformation(availableWidth: max(0, proxy.size.width - 40))
                        captureInformation
                        diagnostics
                    }
                    .frame(maxWidth: 900, alignment: .leading)
                    .padding(20)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .textSelection(.enabled)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    headingText
                    Spacer(minLength: 12)
                    if let salary = item.salary, !salary.isEmpty {
                        Text(salary)
                            .font(.title3)
                            .fontWeight(.medium)
                            .multilineTextAlignment(.trailing)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    headingText
                    if let salary = item.salary, !salary.isEmpty {
                        Text(salary)
                            .font(.title3)
                            .fontWeight(.medium)
                    }
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    headerTags
                    Spacer(minLength: 8)
                    headerActions
                }
                VStack(alignment: .leading, spacing: 6) {
                    headerTags
                    HStack {
                        Spacer(minLength: 0)
                        headerActions
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var headerTags: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 7) {
                InboxDetailTag(item.posting.job.locationText)
                InboxDetailTag(item.posting.job.experienceText)
                InboxDetailTag(item.posting.job.educationText)
                InboxDetailTag(item.posting.job.pageTags?.joined(separator: " · "))
            }
            VStack(alignment: .leading, spacing: 6) {
                InboxDetailTag(item.posting.job.locationText)
                InboxDetailTag(item.posting.job.experienceText)
                InboxDetailTag(item.posting.job.educationText)
                InboxDetailTag(item.posting.job.pageTags?.joined(separator: " · "))
            }
        }
    }

    private var headerActions: some View {
        HStack(spacing: 10) {
            if let sourceURL {
                SafariJobLink(url: sourceURL, page: .inbox)
            }

            Button(action: onToggleStatus) {
                Image(systemName: item.collectionStatus == .dismissed ? "arrow.uturn.backward" : "eye.slash")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
            .disabled(!canDelete || item.applicationID != nil)
            .help(item.applicationID != nil ? String(localized: "inbox.status.linked") : (!canDelete ? String(localized: "project.notWritable") : (item.collectionStatus == .dismissed ? String(localized: "inbox.status.restore") : String(localized: "inbox.status.dismiss"))))
            .accessibilityLabel(item.collectionStatus == .dismissed ? String(localized: "inbox.status.restore") : String(localized: "inbox.status.dismiss"))

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.red)
            .contentShape(Rectangle())
            .disabled(!canDelete)
            .help("inbox.delete.help")
            .accessibilityLabel("inbox.delete.help")
        }
        .font(.body)
    }

    private var sourceURL: URL? {
        SafariTabLocatorService.sourceURL(item.posting.metadata.sourceURL)
    }

    private var headingText: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.role)
                .font(.title2)
                .fontWeight(.semibold)
                .fixedSize(horizontal: false, vertical: true)
            Text(item.company)
                .font(.headline)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var jobDescription: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("posting.fullDescription")
                .font(.title3)
                .fontWeight(.semibold)

            if let description = item.posting.job.description?.trimmingCharacters(in: .whitespacesAndNewlines), !description.isEmpty {
                Text(description)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            } else {
                ContentUnavailableView(
                    "posting.noDescription",
                    systemImage: "doc.text",
                    description: Text("inbox.posting.noDescription")
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func supportingInformation(availableWidth: CGFloat) -> some View {
        let information = postingInformation
        if !information.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("inbox.posting.details")
                    .font(.headline)
                if availableWidth >= 540 {
                    LazyVGrid(
                        columns: [GridItem(.flexible(minimum: 180), spacing: 24), GridItem(.flexible(minimum: 180), spacing: 24)],
                        alignment: .leading,
                        spacing: 16
                    ) {
                        ForEach(information) { InboxInformationCell(item: $0) }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(information) { InboxInformationCell(item: $0) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var captureInformation: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("inbox.capture.details")
                .font(.headline)
            VStack(alignment: .leading, spacing: 8) {
                InboxInformationCell(item: .init("field.source", item.captureSource.displayName))
                InboxInformationCell(item: .init("inbox.capture.date", InboxDateFormatting.localizedCaptureDate(item.capturedAt)))
                InboxInformationCell(item: .init("field.status", item.collectionStatus.displayName))
                if let applicationID = item.applicationID, !applicationID.isEmpty {
                    InboxInformationCell(item: .init("inbox.history.applicationID", applicationID))
                }
                if duplicateCount > 1 {
                    Label(String(localized: "inbox.duplicate.detail", defaultValue: "\(duplicateCount) Inbox records share this source link."), systemImage: "link")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func historyMatchSection(title: LocalizedStringKey) -> some View {
        historyMatchContainer {
            Label(title, systemImage: "info.circle")
                .font(.subheadline)
                .fontWeight(.semibold)
                .foregroundStyle(.primary)

            switch history {
            case let .linked(application), let .sameJob(application):
                historyApplicationDetails(application)
            case let .similar(applications):
                ForEach(applications.prefix(3)) { application in
                    historyApplicationDetails(application)
                    if application.id != applications.prefix(3).last?.id {
                        Divider()
                    }
                }
                if applications.count > 3 {
                    Text(String(localized: "inbox.history.moreCandidates", defaultValue: "\(applications.count - 3) more candidates"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .missingLinkedApplication:
                Text("inbox.history.missingLink.detail")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .noMatch, .notComputed:
                EmptyView()
            }
        }
    }

    private func historyApplicationDetails(_ application: JobApplication) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(application.role)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .lineLimit(2)
                    .layoutPriority(1)

                InboxHistoryTag(
                    text: Text(ApplicationDisplayLabel.status(application.status)),
                    tone: historyTagTone(for: application.status)
                )
                    .fixedSize(horizontal: true, vertical: false)
            }

            Text(application.company)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            historyMetadata(for: application)

            HStack {
                Spacer(minLength: 0)
                Button("inbox.history.open") {
                    onOpenApplication(application.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func historyMatchContainer<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7, content: content)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func historyMetadata(for application: JobApplication) -> some View {
        let date = application.appliedDate.map { DateOnly.display($0) } ?? String(localized: "inbox.history.noDate")
        let stage = applicationHistoryStageLabel(application)
        return Text(String(localized: "inbox.history.summary", defaultValue: "Applied: \(date) · Stage: \(stage)"))
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var diagnostics: some View {
        DisclosureGroup("inbox.extraction.diagnostics") {
            VStack(alignment: .leading, spacing: 10) {
                InboxInformationCell(item: .init("inbox.extraction.status", item.posting.metadata.status))
                InboxInformationCell(item: .init("posting.extractedAt", InboxDateFormatting.localizedCaptureDate(item.posting.metadata.extractedAt)))
                InboxInformationCell(item: .init("posting.sourceURL", item.posting.metadata.sourceURL))
                InboxInformationCell(item: .init("inbox.extraction.missing", item.posting.metadata.missingFields.isEmpty ? nil : item.posting.metadata.missingFields.joined(separator: ", ")))
                InboxInformationCell(item: .init("inbox.extraction.errors", item.posting.metadata.errors.isEmpty ? nil : item.posting.metadata.errors.joined(separator: ", ")))
            }
            .padding(.top, 10)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var postingInformation: [InboxInformation] {
        [
            InboxInformation("posting.recruiter", recruiterText),
            InboxInformation("posting.address", item.posting.workplace.addressText),
            InboxInformation("posting.companySize", item.posting.company.sizeText),
            InboxInformation("posting.industry", item.posting.company.industryText),
            InboxInformation("posting.financing", item.posting.company.financingText),
        ]
        .filter { $0.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
    }
}

private struct InboxDetailTag: View {
    let value: String?

    init(_ value: String?) {
        self.value = value
    }

    var body: some View {
        if let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            Text(value)
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.quaternary, in: Capsule())
        }
    }
}

private struct InboxInformation: Identifiable {
    let label: String
    let value: String?

    init(_ label: String, _ value: String?) {
        self.label = label
        self.value = value
    }

    var id: String { label }
}

private struct InboxInformationCell: View {
    let item: InboxInformation

    var body: some View {
        if let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(LocalizedStringKey(item.label))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

enum InboxDateFormatting {
    static func localizedCaptureDate(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return parseISO8601(value)?.formatted(date: .abbreviated, time: .shortened) ?? compactFallback(value)
    }

    static func localizedCaptureDate(_ value: String) -> String {
        localizedCaptureDate(Optional(value)) ?? value
    }

    private static func parseISO8601(_ value: String) -> Date? {
        let withFractionalSeconds = ISO8601DateFormatter()
        withFractionalSeconds.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractionalSeconds.date(from: value) { return date }

        return ISO8601DateFormatter().date(from: value)
    }

    private static func compactFallback(_ value: String) -> String {
        guard let datePart = value.split(separator: "T").first, datePart.count == 10 else { return value }
        return String(datePart)
    }
}
