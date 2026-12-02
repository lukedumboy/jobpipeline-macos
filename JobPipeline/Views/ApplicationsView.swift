import SwiftUI

struct ApplicationsView: View {
    private enum JobFitFilter: Hashable {
        case all
        case minimumScore(Int)
        case unscored

        static let minimumScores = [90, 85, 80, 70]
    }

    private enum ApplicationSortColumn {
        case appliedDate
        case company
        case role
        case priority
        case status
        case stage
        case salary
        case matchScore
        case lastUpdated
    }

    private struct UnifiedSearchResult {
        let application: JobApplication
        let label: String
        let relevance: Int
    }

    private struct SearchSnapshot {
        let applications: [JobApplication]
        let resultByID: [JobApplication.ID: UnifiedSearchResult]

        var count: Int { applications.count }
    }

    let applications: [JobApplication]
    let events: [JobEvent]
    @ObservedObject var store: ProjectStore
    @Binding var hasUnsavedChanges: Bool
    @Binding var externalSaveRequest: UUID?
    @Binding var externalDiscardRequest: UUID?
    @Binding var requestedApplicationID: JobApplication.ID?
    let onExternalSaveComplete: (Bool) -> Void

    @State private var selection: JobApplication.ID?
    @State private var draft: ApplicationDraft?
    @State private var scoreInput = ""
    @State private var searchText = ""
    @State private var searchSnapshot: SearchSnapshot?
    @FocusState private var isSearchFocused: Bool
    @FocusState private var isTableFocused: Bool
    @State private var jobFitFilter: JobFitFilter = .all
    @State private var statusFilter: String?
    @State private var priorityFilter: String?
    @State private var stageFilter: String?
    @State private var isMoreFiltersPresented = false
    @State private var sortOrder: [KeyPathComparator<JobApplication>] = [
        KeyPathComparator(\JobApplication.tableAppliedDate, order: .reverse)
    ]
    @State private var pendingSelection: JobApplication.ID?
    @State private var focusTableAfterPendingSelection = false
    @State private var pendingDeletedEventIDs: Set<JobEvent.ID> = []
    @State private var showUnsavedSelectionConfirmation = false
    @State private var isSaving = false
    @State private var saveError: ProjectWriteError?

    private var priorities: [String] {
        Array(Set(applications.map(\.priority)))
            .sorted { prioritySortOrder($0) < prioritySortOrder($1) }
    }
    private var statuses: [String] { Array(Set(applications.map(\.status))).sorted() }
    private var stages: [String] { Array(Set(applications.compactMap(\.stage).filter { !$0.isEmpty })).sorted() }
    private var detailIsDirty: Bool { (draft?.isDirty ?? false) || (draft.map { scoreInput != $0.matchScore } ?? false) || !pendingDeletedEventIDs.isEmpty }
    private var activeMoreFilterCount: Int { (priorityFilter == nil ? 0 : 1) + (stageFilter == nil ? 0 : 1) }
    private var searchTextBinding: Binding<String> {
        Binding(
            get: { searchText },
            set: { value in
                searchText = value
                refreshSearchSnapshot(query: value)
            }
        )
    }

    private var activeFilterApplications: [JobApplication] {
        applications.filter { application in
            matchesJobFit(application)
                && (statusFilter == nil || application.status == statusFilter)
                && (priorityFilter == nil || application.priority == priorityFilter)
                && (stageFilter == nil || application.stage == stageFilter)
        }
    }

    private var displayedSearchSnapshot: SearchSnapshot {
        // The first body evaluation can precede onAppear. Later updates are
        // driven explicitly by the search/filter/data change handlers below.
        searchSnapshot ?? makeSearchSnapshot(query: searchText)
    }

    private var activeSortColumn: ApplicationSortColumn {
        guard let keyPath = sortOrder.first?.keyPath else { return .appliedDate }
        if keyPath == \JobApplication.tableAppliedDate { return .appliedDate }
        if keyPath == \JobApplication.company { return .company }
        if keyPath == \JobApplication.role { return .role }
        if keyPath == \JobApplication.tablePriorityRank { return .priority }
        if keyPath == \JobApplication.status { return .status }
        if keyPath == \JobApplication.tableStage { return .stage }
        if keyPath == \JobApplication.tableSalaryMinimum { return .salary }
        if keyPath == \JobApplication.tableMatchScore { return .matchScore }
        if keyPath == \JobApplication.tableLastUpdated { return .lastUpdated }
        return .appliedDate
    }

    private var sortAscending: Bool {
        sortOrder.first?.order == .forward
    }

    private var selectFirstJobAction: JobListCommandAction? {
        guard !displayedSearchSnapshot.applications.isEmpty, !showUnsavedSelectionConfirmation else { return nil }
        return JobListCommandAction(page: .applications) {
            guard let first = displayedSearchSnapshot.applications.first, !showUnsavedSelectionConfirmation else { return }
            requestSelection(first.id, focusTable: true)
        }
    }

    var body: some View {
        PersistentSplitView(
            persistenceKey: "JobPipeline.Applications.MasterDetail",
            masterMinimumWidth: 520,
            detailMinimumWidth: 420,
            detailMaximumWidth: 800,
            defaultDetailWidth: 600
        ) {
            masterPane
        } detail: {
            detailPane
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .searchable(text: searchTextBinding, prompt: "search.applications")
        .searchFocused($isSearchFocused)
        .focusedSceneValue(\.jobPipelineSearchFieldFocus, $isSearchFocused)
        .focusedSceneValue(\.selectFirstJob, selectFirstJobAction)
        .onAppear {
            refreshSearchSnapshot()
            revealRequestedApplicationIfNeeded()
        }
        .onChange(of: searchText) { _, _ in clearInvalidSelection() }
        .onChange(of: jobFitFilter) { _, _ in refreshSearchSnapshot(); clearInvalidSelection() }
        .onChange(of: statusFilter) { _, _ in refreshSearchSnapshot(); clearInvalidSelection() }
        .onChange(of: priorityFilter) { _, _ in refreshSearchSnapshot(); clearInvalidSelection() }
        .onChange(of: stageFilter) { _, _ in refreshSearchSnapshot(); clearInvalidSelection() }
        .onChange(of: sortOrder) { _, _ in refreshSearchSnapshot() }
        .onChange(of: applications) { _, _ in refreshSearchSnapshot(); clearInvalidSelection() }
        .onChange(of: requestedApplicationID) { _, _ in revealRequestedApplicationIfNeeded() }
        .onChange(of: detailIsDirty) { _, dirty in hasUnsavedChanges = dirty }
        .onChange(of: externalDiscardRequest) { _, request in
            guard request != nil else { return }
            cancelEditing()
            externalDiscardRequest = nil
        }
        .onChange(of: externalSaveRequest) { _, request in
            guard request != nil else { return }
            saveCurrentDraft { success in
                externalSaveRequest = nil
                onExternalSaveComplete(success)
            }
        }
        .confirmationDialog("draft.unsaved.title", isPresented: $showUnsavedSelectionConfirmation) {
            Button("action.save") { saveCurrentDraft { if $0 { commitPendingSelection() } } }
            Button("action.discardChanges", role: .destructive) { cancelEditing(); commitPendingSelection() }
            Button("action.cancel", role: .cancel) {
                pendingSelection = selection
                focusTableAfterPendingSelection = false
            }
        } message: {
            Text("draft.switch.message")
        }
        .alert("draft.save.failed", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("action.ok", role: .cancel) { saveError = nil }
        } message: {
            Text(saveError?.displayMessage ?? String(localized: "error.unknown"))
        }
        .navigationTitle(ProjectPage.applications.title)
    }

    private var tableSelection: Binding<JobApplication.ID?> {
        Binding(get: { selection }, set: { requestSelection($0) })
    }

    private var masterPane: some View {
        let snapshot = displayedSearchSnapshot
        return VStack(spacing: 0) {
            filters(resultCount: snapshot.count)
            if applications.isEmpty {
                ContentUnavailableView("applications.empty", systemImage: "briefcase", description: Text("applications.empty.description"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if snapshot.applications.isEmpty {
                ContentUnavailableView("applications.noResults", systemImage: "magnifyingglass", description: Text("applications.noResults.description"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(snapshot.applications, selection: tableSelection, sortOrder: $sortOrder) {
                    TableColumn("field.appliedDate", value: \.tableAppliedDate) { Text($0.appliedDate.map { DateOnly.display($0) } ?? "—") }
                        .width(min: 112, ideal: 118, max: 132)
                    TableColumn("field.updated", value: \.tableLastUpdated) { Text($0.lastUpdated.map { DateOnly.display($0) } ?? "—") }
                        .width(min: 128, ideal: 135, max: 150)
                    TableColumn("field.company", value: \.company) { application in
                        HStack(spacing: 6) {
                            Text(application.company).lineLimit(1)
                            if let label = snapshot.resultByID[application.id]?.label {
                                Text(localizedSearchLabel(label))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                        .width(min: 190, ideal: 230, max: 340)
                    TableColumn("field.role", value: \.role) { Text($0.role) }
                        .width(min: 220, ideal: 270, max: 400)
                    TableColumn("field.priority", value: \.tablePriorityRank) { Text(ApplicationDisplayLabel.priority($0.priority)) }
                        .width(min: 90, ideal: 100, max: 120)
                    TableColumn("field.status", value: \.status) { Text(ApplicationDisplayLabel.status($0.status)) }
                        .width(min: 100, ideal: 110, max: 140)
                    TableColumn("field.stage", value: \.tableStage) { Text($0.stage.map(ApplicationDisplayLabel.stage) ?? "—") }
                        .width(min: 130, ideal: 150, max: 230)
                    TableColumn("field.score", value: \.tableMatchScore) { application in
                        Text(application.assessment.matchScore.map { "\($0)/100" } ?? String(localized: "filter.unscored"))
                    }.width(min: 90, ideal: 100, max: 120)
                    TableColumn("field.salary", value: \.tableSalaryMinimum) { Text($0.salary ?? "—") }
                        .width(min: 120, ideal: 140, max: 190)
                }
                .focused($isTableFocused)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private var detailPane: some View {
        if let draft {
            ApplicationDetailView(
                draft: binding(for: draft), scoreInput: $scoreInput, events: events, pendingDeletedEventIDs: pendingDeletedEventIDs,
                existingStages: stages, writeAccess: store.writeAccess, isSaving: isSaving, detailIsDirty: detailIsDirty,
                onSave: { saveCurrentDraft() }, onCancel: cancelEditing,
                onMarkEventForDeletion: markEventForDeletion, onReauthorize: store.reauthorizeForWriting
            )
        } else if displayedSearchSnapshot.applications.isEmpty {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("applications.choose", systemImage: "briefcase")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func filters(resultCount: Int) -> some View {
        ViewThatFits(in: .horizontal) {
            filterControls(horizontal: true, resultCount: resultCount)
            filterControls(horizontal: false, resultCount: resultCount)
        }
        .padding(12)
    }

    @ViewBuilder
    private func filterControls(horizontal: Bool, resultCount: Int) -> some View {
        if horizontal {
            HStack(spacing: 10) {
                jobFitPicker
                statusPicker
                moreFiltersButton
                Spacer(minLength: 0)
                self.resultCount(resultCount)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    jobFitPicker
                    statusPicker
                    moreFiltersButton
                }
                self.resultCount(resultCount)
            }
        }
    }

    private func refreshSearchSnapshot(query: String? = nil) {
        searchSnapshot = makeSearchSnapshot(query: query ?? searchText)
    }

    private func makeSearchSnapshot(query rawQuery: String) -> SearchSnapshot {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = activeFilterApplications
        guard !query.isEmpty else {
            return SearchSnapshot(applications: filtered.sorted(by: sortsBefore), resultByID: [:])
        }

        let companyMatches = Dictionary(
            uniqueKeysWithValues: ApplicationCompanySearchService()
                .matches(in: filtered, query: query)
                .map { ($0.id, $0) }
        )
        let results = filtered.compactMap { application in
            unifiedSearchResult(for: application, query: query, companyMatch: companyMatches[application.id])
        }
        .sorted(by: unifiedSearchSortsBefore)
        let orderedApplications: [JobApplication]
        if activeSortColumn == .appliedDate, !sortAscending {
            orderedApplications = results.map(\.application)
        } else {
            orderedApplications = results.map(\.application).sorted(by: sortsBefore)
        }
        return SearchSnapshot(
            applications: orderedApplications,
            resultByID: Dictionary(uniqueKeysWithValues: results.map { ($0.application.id, $0) })
        )
    }

    private func unifiedSearchResult(
        for application: JobApplication,
        query: String,
        companyMatch: ApplicationCompanySearchService.Match?
    ) -> UnifiedSearchResult? {
        var candidates: [(label: String, relevance: Int)] = []

        if let companyMatch {
            candidates.append((companyMatch.matchType.displayName, companyMatch.score))
        }
        if let relevance = textRelevance(application.role, query: query) {
            candidates.append(("岗位匹配", relevance))
        }
        if textRelevance(application.notes, query: query) != nil {
            candidates.append(("内容匹配", 420))
        }
        if textRelevance(application.posting.job.description, query: query) != nil {
            candidates.append(("内容匹配", 380))
        }

        guard let best = candidates.max(by: { lhs, rhs in
            lhs.relevance == rhs.relevance
                ? lhs.label.localizedStandardCompare(rhs.label) == .orderedDescending
                : lhs.relevance < rhs.relevance
        }) else { return nil }
        return UnifiedSearchResult(application: application, label: best.label, relevance: best.relevance)
    }

    private func textRelevance(_ value: String?, query: String) -> Int? {
        guard let value,
              !value.isEmpty,
              !query.isEmpty,
              value.localizedCaseInsensitiveContains(query) else { return nil }
        if value.compare(query, options: .caseInsensitive) == .orderedSame { return 900 }
        if value.range(of: query, options: [.caseInsensitive, .anchored]) != nil { return 700 }
        return 520
    }

    private func unifiedSearchSortsBefore(_ lhs: UnifiedSearchResult, _ rhs: UnifiedSearchResult) -> Bool {
        if lhs.relevance != rhs.relevance { return lhs.relevance > rhs.relevance }
        let leftDate = dateOnly(lhs.application.lastUpdated)
        let rightDate = dateOnly(rhs.application.lastUpdated)
        switch (leftDate, rightDate) {
        case let (left?, right?) where left != right:
            return left > right
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            return applicationIDNumber(lhs.application.id) > applicationIDNumber(rhs.application.id)
        }
    }

    private var jobFitPicker: some View {
        Picker("applications.filter.jobFit", selection: $jobFitFilter) {
            Text("filter.allScores").tag(JobFitFilter.all)
            Divider()
            ForEach(JobFitFilter.minimumScores, id: \.self) { minimum in
                Text("≥\(minimum)").tag(JobFitFilter.minimumScore(minimum))
            }
            Text("filter.unscored").tag(JobFitFilter.unscored)
        }
        .frame(maxWidth: 155)
    }

    private var statusPicker: some View {
        Picker("field.status", selection: $statusFilter) {
            Text("filter.allStatuses").tag(String?.none)
            ForEach(statuses, id: \.self) { Text(ApplicationDisplayLabel.status($0)).tag(Optional($0)) }
        }
        .frame(maxWidth: 155)
    }

    private var moreFiltersButton: some View {
        Button {
            isMoreFiltersPresented = true
        } label: {
            Label(activeMoreFilterCount == 0 ? String(localized: "filter.more") : String(localized: "filter.moreCount", defaultValue: "More Filters (\(activeMoreFilterCount))"), systemImage: "line.3.horizontal.decrease.circle")
        }
        .popover(isPresented: $isMoreFiltersPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 14) {
                Text("filter.more").font(.headline)
                Picker("applications.filter.followUpPriority", selection: $priorityFilter) {
                    Text("filter.allPriorities").tag(String?.none)
                    ForEach(priorities, id: \.self) { Text(ApplicationDisplayLabel.priority($0)).tag(Optional($0)) }
                }
                Picker("field.stage", selection: $stageFilter) {
                    Text("filter.allStages").tag(String?.none)
                    ForEach(stages, id: \.self) { Text(ApplicationDisplayLabel.stage($0)).tag(Optional($0)) }
                }
                Divider()
                Button("filter.clearAll", role: .destructive, action: clearFilters)
                    .disabled(!hasActiveFilters)
            }
            .padding()
            .frame(width: 270)
        }
    }

    private func resultCount(_ count: Int) -> some View {
        Text(String(localized: "applications.resultCount", defaultValue: "\(count) results"))
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
    }

    private var hasActiveFilters: Bool {
        jobFitFilter != .all || statusFilter != nil || priorityFilter != nil || stageFilter != nil
    }

    private func clearFilters() {
        jobFitFilter = .all
        statusFilter = nil
        priorityFilter = nil
        stageFilter = nil
    }

    private func matchesJobFit(_ application: JobApplication) -> Bool {
        let score = application.assessment.matchScore
        switch jobFitFilter {
        case .all: return true
        case .unscored: return score == nil
        case let .minimumScore(minimum): return score.map { $0 >= minimum } ?? false
        }
    }

    private func prioritySortOrder(_ priority: String) -> Int {
        switch priority {
        case "high": 0
        case "medium": 1
        case "low": 2
        case "watch": 3
        default: 100
        }
    }

    private func binding(for currentDraft: ApplicationDraft) -> Binding<ApplicationDraft> {
        Binding(get: { draft ?? currentDraft }, set: { draft = $0 })
    }

    private func sortsBefore(_ lhs: JobApplication, _ rhs: JobApplication) -> Bool {
        let lhsIsEmpty = isEmptySortValue(in: lhs)
        let rhsIsEmpty = isEmptySortValue(in: rhs)
        if lhsIsEmpty != rhsIsEmpty { return !lhsIsEmpty }

        let comparison: ComparisonResult
        switch activeSortColumn {
        case .appliedDate:
            comparison = compareOptionalDate(lhs.appliedDate, rhs.appliedDate)
        case .company:
            comparison = lhs.company.localizedStandardCompare(rhs.company)
        case .role:
            comparison = lhs.role.localizedStandardCompare(rhs.role)
        case .priority:
            comparison = comparePriority(lhs.priority, rhs.priority)
        case .status:
            comparison = lhs.status.localizedStandardCompare(rhs.status)
        case .stage:
            comparison = compareOptionalText(lhs.stage, rhs.stage)
        case .salary:
            comparison = compareOptionalNumber(lhs.tableSalaryMinimumValue, rhs.tableSalaryMinimumValue)
        case .matchScore:
            comparison = compareOptionalNumber(lhs.assessment.matchScore, rhs.assessment.matchScore)
        case .lastUpdated:
            comparison = compareOptionalDate(lhs.lastUpdated, rhs.lastUpdated)
        }

        if comparison == .orderedSame {
            return applicationIDNumber(lhs.id) > applicationIDNumber(rhs.id)
        }
        return sortAscending ? comparison == .orderedAscending : comparison == .orderedDescending
    }

    private func compareOptionalText(_ lhs: String?, _ rhs: String?) -> ComparisonResult {
        let left = lhs?.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = rhs?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (left?.isEmpty == false ? left : nil, right?.isEmpty == false ? right : nil) {
        case let (left?, right?): return left.localizedStandardCompare(right)
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        }
    }

    private func compareOptionalDate(_ lhs: String?, _ rhs: String?) -> ComparisonResult {
        switch (dateOnly(lhs), dateOnly(rhs)) {
        case let (left?, right?) where left < right: return .orderedAscending
        case let (left?, right?) where left > right: return .orderedDescending
        case (_?, _?): return .orderedSame
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        }
    }

    private func dateOnly(_ value: String?) -> Date? {
        guard let value else { return nil }
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    private func compareOptionalNumber(_ lhs: Int?, _ rhs: Int?) -> ComparisonResult {
        switch (lhs, rhs) {
        case let (left?, right?) where left < right: return .orderedAscending
        case let (left?, right?) where left > right: return .orderedDescending
        case (_?, _?): return .orderedSame
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        }
    }

    private func comparePriority(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let rank: [String: Int] = ["high": 3, "medium": 2, "low": 1, "watch": 0]
        let left = rank[lhs, default: -1]
        let right = rank[rhs, default: -1]
        if left == right { return lhs.localizedStandardCompare(rhs) }
        return left > right ? .orderedAscending : .orderedDescending
    }

    private func applicationIDNumber(_ id: String) -> Int {
        Int(id.split(separator: "_").last ?? "") ?? 0
    }

    private func isEmptySortValue(in application: JobApplication) -> Bool {
        switch activeSortColumn {
        case .appliedDate: return application.appliedDate?.isEmpty != false
        case .stage: return application.stage?.isEmpty != false
        case .salary: return application.tableSalaryMinimumValue == nil
        case .matchScore: return application.assessment.matchScore == nil
        case .lastUpdated: return application.lastUpdated?.isEmpty != false
        case .company, .role, .priority, .status: return false
        }
    }

    private func requestSelection(_ newSelection: JobApplication.ID?, focusTable: Bool = false) {
        if newSelection == selection {
            if focusTable { focusApplicationsTable() }
            return
        }

        if detailIsDirty {
            pendingSelection = newSelection
            focusTableAfterPendingSelection = focusTable
            showUnsavedSelectionConfirmation = true
        } else {
            selection = newSelection
            loadDraft(for: newSelection)
            if focusTable { focusApplicationsTable() }
        }
    }

    private func focusApplicationsTable() {
        isSearchFocused = false
        isTableFocused = true
    }

    private func revealRequestedApplicationIfNeeded() {
        guard let requestedApplicationID else { return }
        guard applications.contains(where: { $0.id == requestedApplicationID }) else {
            self.requestedApplicationID = nil
            return
        }

        searchText = ""
        jobFitFilter = .all
        statusFilter = nil
        priorityFilter = nil
        stageFilter = nil
        refreshSearchSnapshot()
        requestSelection(requestedApplicationID)
        self.requestedApplicationID = nil
    }

    private func commitPendingSelection() {
        selection = pendingSelection
        loadDraft(for: pendingSelection)
        pendingSelection = nil
        if focusTableAfterPendingSelection { focusApplicationsTable() }
        focusTableAfterPendingSelection = false
    }

    private func loadDraft(for id: JobApplication.ID?) {
        pendingDeletedEventIDs.removeAll()
        if let id, let application = applications.first(where: { $0.id == id }) {
            let loaded = ApplicationDraft(application: application)
            draft = loaded
            scoreInput = loaded.matchScore
        } else {
            draft = nil
            scoreInput = ""
        }
        hasUnsavedChanges = false
    }

    private func clearInvalidSelection() {
        guard let selection, !displayedSearchSnapshot.applications.contains(where: { $0.id == selection }) else { return }
        requestSelection(nil)
    }

    private func cancelEditing() {
        loadDraft(for: selection)
        hasUnsavedChanges = false
    }

    private func markEventForDeletion(_ eventID: JobEvent.ID) {
        pendingDeletedEventIDs.insert(eventID)
    }

    private func saveCurrentDraft(completion: @escaping (Bool) -> Void = { _ in }) {
        guard var draft, detailIsDirty else { completion(true); return }
        if scoreInput.isEmpty {
            draft.matchScore = ""
        } else {
            guard scoreInput.utf8.allSatisfy({ (48...57).contains($0) }),
                  let score = Int(scoreInput), (0...100).contains(score) else {
                saveError = .invalidData(String(localized: "draft.score.invalid"))
                completion(false)
                return
            }
            draft.matchScore = String(score)
        }
        isSaving = true
        defer { isSaving = false }
        do {
            let project = try store.save(draft: draft, deletingEventIDs: pendingDeletedEventIDs)
            if let updated = project.applications.first(where: { $0.id == draft.applicationID }) {
                let loaded = ApplicationDraft(application: updated)
                self.draft = loaded
                scoreInput = loaded.matchScore
            }
            pendingDeletedEventIDs.removeAll()
            hasUnsavedChanges = false
            completion(true)
        } catch let error as ProjectWriteError {
            saveError = error
            completion(false)
        } catch {
            saveError = .writeFailed(error.localizedDescription)
            completion(false)
        }
    }
}

private extension JobApplication {
    var tableAppliedDate: String { appliedDate ?? "" }
    var tableStage: String { stage ?? "" }
    var tableLastUpdated: String { lastUpdated ?? "" }
    var tablePriorityRank: Int {
        switch priority {
        case "high": 3
        case "medium": 2
        case "low": 1
        case "watch": 0
        default: -1
        }
    }
    var tableMatchScore: Int { assessment.matchScore ?? -1 }
    var tableSalaryMinimum: Int { tableSalaryMinimumValue ?? -1 }
    var tableSalaryMinimumValue: Int? {
        guard let salary, let range = salary.range(of: #"\d+(?:\.\d+)?"#, options: .regularExpression) else { return nil }
        return Int((Double(salary[range]) ?? 0) * 100)
    }
}

struct ApplicationDetailView: View {
    private enum DetailSection: String, CaseIterable, Identifiable {
        case posting = "Posting"
        case assessment = "Assessment"
        case tracking = "Tracking"

        var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .posting: "applications.section.posting"
            case .assessment: "applications.section.assessment"
            case .tracking: "applications.section.tracking"
            }
        }
    }

    @Binding var draft: ApplicationDraft
    @Binding var scoreInput: String
    let events: [JobEvent]
    let pendingDeletedEventIDs: Set<JobEvent.ID>
    let existingStages: [String]
    let writeAccess: ProjectWriteAccess
    let isSaving: Bool
    let detailIsDirty: Bool
    let onSave: () -> Void
    let onCancel: () -> Void
    let onMarkEventForDeletion: (JobEvent.ID) -> Void
    let onReauthorize: () -> Void
    @State private var selectedSection: DetailSection = .posting

    private var timeline: [JobEvent] {
        events.filter { $0.applicationID == draft.applicationID && !pendingDeletedEventIDs.contains($0.id) }
            .sorted(by: PipelineMetrics.eventOrder)
    }
    private var priorityOptions: [String] { options(base: ["high", "medium", "low", "watch"], current: draft.priority) }
    private var statusOptions: [String] { options(base: ["applied", "active", "offer", "rejected", "paused", "withdrawn"], current: draft.status) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                editorActions
                header
                Picker("applications.detail", selection: $selectedSection) {
                    ForEach(DetailSection.allCases) { section in
                        Text(section.title).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.horizontal)
            .padding(.top)
            .padding(.bottom, 12)

            Divider()

            GeometryReader { proxy in
                ScrollView {
                    sectionContent(availableWidth: max(0, proxy.size.width - 32))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle(draft.company)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func sectionContent(availableWidth: CGFloat) -> some View {
        switch selectedSection {
        case .posting:
            postingSection(availableWidth: availableWidth)
        case .assessment:
            assessmentSection
        case .tracking:
            trackingSection(availableWidth: availableWidth)
        }
    }

    private var editorActions: some View {
        HStack {
            if writeAccess == .writable {
                Button("action.cancel", action: onCancel).disabled(!detailIsDirty || isSaving)
                Button(action: onSave) {
                    Text(isSaving ? LocalizedStringKey("draft.saving") : LocalizedStringKey("action.save"))
                }.keyboardShortcut("s").disabled(!detailIsDirty || isSaving)
            } else if writeAccess == .unavailable {
                Label("workspace.unavailable.short", systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                Button("action.cancel", action: onCancel).disabled(!detailIsDirty || isSaving)
            } else {
                Label("draft.readOnly", systemImage: "lock.fill").foregroundStyle(.secondary)
                Button("draft.reauthorize", action: onReauthorize)
            }
            Spacer()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(draft.role).font(.title2).fontWeight(.semibold)
                        Spacer()
                        if let salary = draft.salary { Text(salary).font(.title3).fontWeight(.medium) }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(draft.role).font(.title2).fontWeight(.semibold)
                        if let salary = draft.salary { Text(salary).font(.title3).fontWeight(.medium) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let url = SafariTabLocatorService.sourceURL(draft.posting.metadata.sourceURL) {
                    SafariJobLink(url: url, page: .applications)
                }
            }
            Text(draft.company).font(.headline).foregroundStyle(.secondary)
            HStack(spacing: 7) {
                detailTag(draft.city)
                detailTag(draft.posting.job.experienceText)
                detailTag(draft.posting.job.educationText)
                Text(ApplicationDisplayLabel.status(draft.status)).font(.caption).fontWeight(.medium).padding(.horizontal, 8).padding(.vertical, 4).background(.quaternary, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 2)
    }

    private func postingSection(availableWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionTitle("applications.section.posting", subtitle: "applications.posting.subtitle")

            if let description = draft.posting.job.description, !description.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("posting.fullDescription").font(.headline)
                    Text(description)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            } else {
                ContentUnavailableView(
                    "posting.noDescription",
                    systemImage: "doc.text",
                    description: Text("applications.posting.legacyDescription")
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }

            let items = postingItems
            if !items.isEmpty {
                Divider()
                if availableWidth >= 500 {
                    LazyVGrid(columns: [GridItem(.flexible(minimum: 180), spacing: 20), GridItem(.flexible(minimum: 180), spacing: 20)], alignment: .leading, spacing: 14) {
                        ForEach(items) { item in infoCell(item) }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(items) { item in infoCell(item) }
                    }
                }
            }
            if postingMissingFieldCount > 0 {
                Text(String(localized: "posting.missingFieldCount", defaultValue: "\(postingMissingFieldCount) original posting fields were not provided."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var assessmentSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionTitle("applications.section.assessment", subtitle: "applications.assessment.subtitle")
            VStack(alignment: .leading, spacing: 6) {
                Text("field.score").font(.headline)
                HStack(spacing: 8) {
                    TextField("filter.unscored", text: $scoreInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                        .accessibilityLabel("applications.score.accessibility")
                        .onSubmit(onSave)
                    Text("/ 100").foregroundStyle(.secondary)
                    Button("action.clear") { scoreInput = "" }
                        .controlSize(.small)
                        .disabled(scoreInput.isEmpty)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("field.notes").font(.headline)
                TextEditor(text: $draft.notes)
                    .font(.body)
                    .frame(maxWidth: .infinity, minHeight: 220, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(writeAccess != .writable || isSaving)
    }

    private func trackingSection(availableWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionTitle("applications.section.tracking", subtitle: "applications.tracking.subtitle")
            trackingFields(isWide: availableWidth >= 500)
                .disabled(writeAccess != .writable || isSaving)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("applications.eventTimeline").font(.headline)
                if timeline.isEmpty { Text("applications.timeline.empty").foregroundStyle(.secondary) }
                else {
                    ForEach(timeline) { event in
                        EventTimelineRow(event: event, canDelete: writeAccess == .writable && !isSaving, onMarkForDeletion: { onMarkEventForDeletion(event.id) })
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func trackingFields(isWide: Bool) -> some View {
        let columns = isWide ? [GridItem(.flexible(minimum: 180), spacing: 20), GridItem(.flexible(minimum: 180), spacing: 20)] : [GridItem(.flexible())]
        LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
            labeledControl("field.status") {
                Picker("field.status", selection: $draft.status) { ForEach(statusOptions, id: \.self) { Text(ApplicationDisplayLabel.status($0)).tag($0) } }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            labeledControl("field.priority") {
                Picker("field.priority", selection: $draft.priority) { ForEach(priorityOptions, id: \.self) { Text(ApplicationDisplayLabel.priority($0)).tag($0) } }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            labeledControl("field.stage") {
                TextField("field.stage", text: $draft.stage, prompt: Text(existingStages.first ?? String(localized: "applications.stage.example")))
                    .textFieldStyle(.roundedBorder)
            }
            labeledControl("field.contact") {
                TextField("field.contact", text: $draft.contactText)
                    .textFieldStyle(.roundedBorder)
            }
            labeledControl("field.source") {
                TextField("field.source", text: $draft.sourceText)
                    .textFieldStyle(.roundedBorder)
            }
            followUpEditor
            readonlyField("field.appliedDate", draft.appliedDate.map { DateOnly.display($0) })
            readonlyField("field.updated", draft.originalLastUpdated.map { DateOnly.display($0) })
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var followUpEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("applications.followUp").font(.headline)
            Toggle("applications.setFollowUp", isOn: Binding(get: { draft.nextFollowUp != nil }, set: { enabled in draft.nextFollowUp = enabled ? (draft.nextFollowUp ?? DateOnly.string(from: .now)) : nil }))
            if draft.nextFollowUp != nil {
                DatePicker("field.date", selection: Binding(get: { DateOnly.date(from: draft.nextFollowUp ?? "") ?? .now }, set: { draft.nextFollowUp = DateOnly.string(from: $0) }), displayedComponents: .date)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func options(base: [String], current: String) -> [String] { Array(Set(base + [current])).sorted() }
    private var recruiterText: String? {
        let parts = [draft.posting.recruiter.name, draft.posting.recruiter.title, draft.posting.recruiter.companyText].compactMap { $0?.isEmpty == false ? $0 : nil }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder private func detailTag(_ value: String?) -> some View {
        if let value, !value.isEmpty { Text(value).font(.caption).padding(.horizontal, 8).padding(.vertical, 4).background(.quaternary, in: Capsule()) }
    }

    private var postingItems: [DetailItem] {
        [
            DetailItem("posting.address", draft.posting.workplace.addressText),
            DetailItem("field.company", draft.posting.company.name),
            DetailItem("posting.companyShortName", draft.posting.company.shortName),
            DetailItem("posting.companySize", draft.posting.company.sizeText),
            DetailItem("posting.industry", draft.posting.company.industryText),
            DetailItem("posting.financing", draft.posting.company.financingText),
            DetailItem("posting.recruiter", recruiterText),
            DetailItem("posting.sourceURL", draft.posting.metadata.sourceURL),
            DetailItem("posting.extractedAt", draft.posting.metadata.extractedAt.map { InboxDateFormatting.localizedCaptureDate($0) }),
            DetailItem("posting.origin", draft.postingOrigin)
        ].compactMap { item in
            guard let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return DetailItem(item.label, value)
        }
    }

    private var postingMissingFieldCount: Int {
        let fields: [String?] = [
            draft.posting.job.description, draft.posting.workplace.addressText,
            draft.posting.company.shortName, draft.posting.company.sizeText,
            draft.posting.company.industryText, draft.posting.company.financingText,
            recruiterText, draft.posting.metadata.sourceURL, draft.posting.metadata.extractedAt
        ]
        return fields.count { $0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false }
    }

    private func sectionTitle(_ title: LocalizedStringKey, subtitle: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.title3).fontWeight(.semibold)
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func infoCell(_ item: DetailItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(LocalizedStringKey(item.label)).font(.caption).foregroundStyle(.secondary)
            Text(item.value ?? "")
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func labeledControl<Content: View>(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.headline)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func readonlyField(_ label: LocalizedStringKey, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.headline)
            Text(value ?? String(localized: "field.notProvided")).foregroundStyle(value == nil ? .tertiary : .primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DetailItem: Identifiable {
    let label: String
    let value: String?
    var id: String { label }

    init(_ label: String, _ value: String?) {
        self.label = label
        self.value = value
    }
}

private struct EventTimelineRow: View {
    let event: JobEvent
    let canDelete: Bool
    let onMarkForDeletion: () -> Void
    @State private var isHovered = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 4) {
                Text(DateOnly.display(event.date)).font(.caption).foregroundStyle(.secondary)
                Text(event.type).fontWeight(.medium)
                if let detail = event.detail, !detail.isEmpty { Text(detail).textSelection(.enabled) }
                Text(String(localized: "applications.timeline.source", defaultValue: "Source: \(event.source) · \(event.id)")).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isHovered && canDelete {
                Button(action: onMarkForDeletion) {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("action.deleteRecord")
                .padding(2)
                .transition(.opacity)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) { isHovered = hovering }
        }
        .contextMenu {
            if canDelete {
                Button("action.deleteRecord", role: .destructive, action: onMarkForDeletion)
            }
        }
    }
}


nonisolated enum ApplicationDisplayLabel {
    static func status(_ value: String) -> String {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "applied": String(localized: "application.status.applied")
        case "active": String(localized: "application.status.active")
        case "offer": String(localized: "application.status.offer")
        case "rejected": String(localized: "application.status.rejected")
        case "paused": String(localized: "application.status.paused")
        case "withdrawn": String(localized: "application.status.withdrawn")
        default: value
        }
    }

    static func priority(_ value: String) -> String {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "high": String(localized: "application.priority.high")
        case "medium": String(localized: "application.priority.medium")
        case "low": String(localized: "application.priority.low")
        case "watch": String(localized: "application.priority.watch")
        default: value
        }
    }

    static func stage(_ value: String) -> String {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "greeting": String(localized: "application.stage.greeting")
        case "resume_sent": String(localized: "application.stage.resume_sent")
        case "interview": String(localized: "application.stage.interview")
        case "offer", "rejected", "paused", "withdrawn": status(value)
        default: value
        }
    }
}

private func localizedSearchLabel(_ value: String) -> String {
    switch value {
        case "精确匹配": String(localized: "applications.search.exact")
        case "前缀匹配": String(localized: "applications.search.prefix")
        case "包含匹配": String(localized: "applications.search.contains")
        case "可能匹配": String(localized: "applications.search.possible")
        case "岗位匹配": String(localized: "applications.search.role")
        case "内容匹配": String(localized: "applications.search.content")
    default: value
    }
}
