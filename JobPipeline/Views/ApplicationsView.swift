import SwiftUI

struct ApplicationsView: View {
    private enum JobFitFilter: Hashable {
        case all
        case unrated
        case rating(String)
    }

    private enum ApplicationSortColumn {
        case appliedDate
        case company
        case role
        case priority
        case status
        case stage
        case salary
        case lastUpdated
    }

    let applications: [JobApplication]
    let events: [JobEvent]
    @ObservedObject var store: ProjectStore
    @Binding var hasUnsavedChanges: Bool
    @Binding var externalSaveRequest: UUID?
    @Binding var externalDiscardRequest: UUID?
    let onExternalSaveComplete: (Bool) -> Void

    @State private var selection: JobApplication.ID?
    @State private var draft: ApplicationDraft?
    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool
    @State private var jobFitFilter: JobFitFilter = .all
    @State private var statusFilter: String?
    @State private var priorityFilter: String?
    @State private var stageFilter: String?
    @State private var isMoreFiltersPresented = false
    @State private var sortOrder: [KeyPathComparator<JobApplication>] = [
        KeyPathComparator(\JobApplication.tableAppliedDate, order: .reverse)
    ]
    @State private var pendingSelection: JobApplication.ID?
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
    private var ratings: [String] {
        Array(Set(applications.compactMap { normalizedRating($0.assessment.rating) }))
            .sorted { lhs, rhs in
                let left = ratingSortOrder(lhs)
                let right = ratingSortOrder(rhs)
                return left == right ? lhs.localizedStandardCompare(rhs) == .orderedAscending : left < right
            }
    }
    private var hasUnratedApplications: Bool { applications.contains { normalizedRating($0.assessment.rating) == nil } }
    private var detailIsDirty: Bool { (draft?.isDirty ?? false) || !pendingDeletedEventIDs.isEmpty }
    private var activeMoreFilterCount: Int { (priorityFilter == nil ? 0 : 1) + (stageFilter == nil ? 0 : 1) }

    private var filteredApplications: [JobApplication] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return applications.filter { application in
            let searchMatches = query.isEmpty || application.company.localizedCaseInsensitiveContains(query) || application.role.localizedCaseInsensitiveContains(query) || (application.notes?.localizedCaseInsensitiveContains(query) ?? false) || (application.posting.job.description?.localizedCaseInsensitiveContains(query) ?? false)
            return searchMatches
                && matchesJobFit(application)
                && (statusFilter == nil || application.status == statusFilter)
                && (priorityFilter == nil || application.priority == priorityFilter)
                && (stageFilter == nil || application.stage == stageFilter)
        }
    }

    private var sortedApplications: [JobApplication] {
        filteredApplications.sorted(by: sortsBefore)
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
        if keyPath == \JobApplication.tableLastUpdated { return .lastUpdated }
        return .appliedDate
    }

    private var sortAscending: Bool {
        sortOrder.first?.order == .forward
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
        .searchable(text: $searchText, prompt: "搜索公司、岗位或备注")
        .searchFocused($isSearchFocused)
        .focusedSceneValue(\.jobPipelineSearchFieldFocus, $isSearchFocused)
        .onChange(of: searchText) { _, _ in clearInvalidSelection() }
        .onChange(of: jobFitFilter) { _, _ in clearInvalidSelection() }
        .onChange(of: statusFilter) { _, _ in clearInvalidSelection() }
        .onChange(of: priorityFilter) { _, _ in clearInvalidSelection() }
        .onChange(of: stageFilter) { _, _ in clearInvalidSelection() }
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
        .confirmationDialog("当前岗位有尚未保存的修改", isPresented: $showUnsavedSelectionConfirmation) {
            Button("保存") { saveCurrentDraft { if $0 { commitPendingSelection() } } }
            Button("放弃修改", role: .destructive) { cancelEditing(); commitPendingSelection() }
            Button("取消", role: .cancel) { pendingSelection = selection }
        } message: {
            Text("切换岗位会丢失未保存的修改。")
        }
        .alert("保存失败", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("好", role: .cancel) { saveError = nil }
        } message: {
            Text(saveError?.localizedDescription ?? "未知错误")
        }
        .navigationTitle("Applications")
    }

    private var tableSelection: Binding<JobApplication.ID?> {
        Binding(get: { selection }, set: requestSelection)
    }

    private var masterPane: some View {
        VStack(spacing: 0) {
            filters
            if filteredApplications.isEmpty {
                ContentUnavailableView("没有符合当前筛选条件的岗位", systemImage: "line.3.horizontal.decrease.circle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(sortedApplications, selection: tableSelection, sortOrder: $sortOrder) {
                    TableColumn("投递日期", value: \.tableAppliedDate) { Text($0.appliedDate ?? "—") }
                        .width(min: 112, ideal: 118, max: 132)
                    TableColumn("最近更新时间", value: \.tableLastUpdated) { Text($0.lastUpdated ?? "—") }
                        .width(min: 128, ideal: 135, max: 150)
                    TableColumn("公司", value: \.company) { Text($0.company) }
                        .width(min: 190, ideal: 230, max: 340)
                    TableColumn("岗位", value: \.role) { Text($0.role) }
                        .width(min: 220, ideal: 270, max: 400)
                    TableColumn("优先级", value: \.tablePriorityRank) { Text($0.priority) }
                        .width(min: 90, ideal: 100, max: 120)
                    TableColumn("状态", value: \.status) { Text($0.status) }
                        .width(min: 100, ideal: 110, max: 140)
                    TableColumn("阶段", value: \.tableStage) { Text($0.stage ?? "—") }
                        .width(min: 130, ideal: 150, max: 230)
                    TableColumn("薪资", value: \.tableSalaryMinimum) { Text($0.salary ?? "—") }
                        .width(min: 120, ideal: 140, max: 190)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private var detailPane: some View {
        if let draft {
            ApplicationDetailView(
                draft: binding(for: draft), events: events, pendingDeletedEventIDs: pendingDeletedEventIDs,
                existingStages: stages, writeAccess: store.writeAccess, isSaving: isSaving, detailIsDirty: detailIsDirty,
                onSave: { saveCurrentDraft() }, onCancel: cancelEditing,
                onMarkEventForDeletion: markEventForDeletion, onReauthorize: store.reauthorizeForWriting
            )
        } else {
            ContentUnavailableView("选择一个岗位", systemImage: "briefcase")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var filters: some View {
        ViewThatFits(in: .horizontal) {
            filterControls(horizontal: true)
            filterControls(horizontal: false)
        }
        .padding(12)
    }

    @ViewBuilder
    private func filterControls(horizontal: Bool) -> some View {
        if horizontal {
            HStack(spacing: 10) {
                jobFitPicker
                statusPicker
                moreFiltersButton
                Spacer(minLength: 0)
                resultCount
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    jobFitPicker
                    statusPicker
                    moreFiltersButton
                }
                resultCount
            }
        }
    }

    private var jobFitPicker: some View {
        Picker("Job Fit", selection: $jobFitFilter) {
            Text("全部评级").tag(JobFitFilter.all)
            if hasUnratedApplications { Text("未评级").tag(JobFitFilter.unrated) }
            if !ratings.isEmpty {
                Divider()
                ForEach(ratings, id: \.self) { rating in
                    Text(rating).tag(JobFitFilter.rating(rating))
                }
            }
        }
        .frame(maxWidth: 155)
    }

    private var statusPicker: some View {
        Picker("Status", selection: $statusFilter) {
            Text("全部状态").tag(String?.none)
            ForEach(statuses, id: \.self) { Text($0).tag(Optional($0)) }
        }
        .frame(maxWidth: 155)
    }

    private var moreFiltersButton: some View {
        Button {
            isMoreFiltersPresented = true
        } label: {
            Label(activeMoreFilterCount == 0 ? "更多筛选" : "更多筛选 (\(activeMoreFilterCount))", systemImage: "line.3.horizontal.decrease.circle")
        }
        .popover(isPresented: $isMoreFiltersPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 14) {
                Text("更多筛选").font(.headline)
                Picker("Follow-up Priority", selection: $priorityFilter) {
                    Text("全部优先级").tag(String?.none)
                    ForEach(priorities, id: \.self) { Text($0).tag(Optional($0)) }
                }
                Picker("Stage", selection: $stageFilter) {
                    Text("全部阶段").tag(String?.none)
                    ForEach(stages, id: \.self) { Text($0).tag(Optional($0)) }
                }
                Divider()
                Button("清除所有筛选", role: .destructive, action: clearFilters)
                    .disabled(!hasActiveFilters)
            }
            .padding()
            .frame(width: 270)
        }
    }

    private var resultCount: some View {
        Text("\(filteredApplications.count) 个结果")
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
        let rating = normalizedRating(application.assessment.rating)
        switch jobFitFilter {
        case .all: return true
        case .unrated: return rating == nil
        case let .rating(expected): return rating == expected
        }
    }

    private func normalizedRating(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value.uppercased()
    }

    private func ratingSortOrder(_ rating: String) -> Int {
        switch rating {
        case "A+": 0
        case "A": 1
        case "A-": 2
        case "B+": 3
        case "B": 4
        case "B-": 5
        case "C": 6
        default: 100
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
        case .lastUpdated: return application.lastUpdated?.isEmpty != false
        case .company, .role, .priority, .status: return false
        }
    }

    private func requestSelection(_ newSelection: JobApplication.ID?) {
        guard newSelection != selection else { return }
        if detailIsDirty {
            pendingSelection = newSelection
            showUnsavedSelectionConfirmation = true
        } else {
            selection = newSelection
            loadDraft(for: newSelection)
        }
    }

    private func commitPendingSelection() {
        selection = pendingSelection
        loadDraft(for: pendingSelection)
        pendingSelection = nil
    }

    private func loadDraft(for id: JobApplication.ID?) {
        pendingDeletedEventIDs.removeAll()
        if let id, let application = applications.first(where: { $0.id == id }) {
            draft = ApplicationDraft(application: application)
        } else {
            draft = nil
        }
        hasUnsavedChanges = false
    }

    private func clearInvalidSelection() {
        guard let selection, !filteredApplications.contains(where: { $0.id == selection }) else { return }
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
        guard let draft, detailIsDirty else { completion(true); return }
        isSaving = true
        defer { isSaving = false }
        do {
            let project = try store.save(draft: draft, deletingEventIDs: pendingDeletedEventIDs)
            if let updated = project.applications.first(where: { $0.id == draft.applicationID }) { self.draft = ApplicationDraft(application: updated) }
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
    }

    @Binding var draft: ApplicationDraft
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
                Picker("详情", selection: $selectedSection) {
                    ForEach(DetailSection.allCases) { section in
                        Text(section.rawValue).tag(section)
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
                Button("取消", action: onCancel).disabled(!detailIsDirty || isSaving)
                Button(isSaving ? "保存中…" : "保存", action: onSave).keyboardShortcut("s").disabled(!detailIsDirty || isSaving)
            } else {
                Label("只读", systemImage: "lock.fill").foregroundStyle(.secondary)
                Button("重新授权编辑权限…", action: onReauthorize)
            }
            Spacer()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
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
            Text(draft.company).font(.headline).foregroundStyle(.secondary)
            HStack(spacing: 7) {
                detailTag(draft.city)
                detailTag(draft.posting.job.experienceText)
                detailTag(draft.posting.job.educationText)
                Text(draft.status).font(.caption).fontWeight(.medium).padding(.horizontal, 8).padding(.vertical, 4).background(.quaternary, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 2)
    }

    private func postingSection(availableWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionTitle("Posting", subtitle: "原始招聘资料仅供查看")

            if let description = draft.posting.job.description, !description.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("完整 JD").font(.headline)
                    Text(description)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            } else {
                ContentUnavailableView(
                    "未提供完整 JD",
                    systemImage: "doc.text",
                    description: Text("此记录来自旧版求职跟踪数据，未包含原始岗位描述。")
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
                Text("另有 \(postingMissingFieldCount) 项原始岗位资料未提供。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var assessmentSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionTitle("Assessment", subtitle: "主观评估与个人备注")
            VStack(alignment: .leading, spacing: 6) {
                Text("Rating").font(.headline)
                Picker("Rating", selection: $draft.rating) {
                    Text("未评级").tag("")
                    ForEach(["A+", "A", "A-", "B+", "B", "B-", "C"], id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .frame(maxWidth: 220, alignment: .leading)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("Notes").font(.headline)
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
            sectionTitle("Tracking", subtitle: "求职进展、联系信息与关联事件")
            trackingFields(isWide: availableWidth >= 500)
                .disabled(writeAccess != .writable || isSaving)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("Event Timeline").font(.headline)
                if timeline.isEmpty { Text("暂无事件").foregroundStyle(.secondary) }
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
            labeledControl("Status") {
                Picker("Status", selection: $draft.status) { ForEach(statusOptions, id: \.self) { Text($0).tag($0) } }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            labeledControl("Priority") {
                Picker("Priority", selection: $draft.priority) { ForEach(priorityOptions, id: \.self) { Text($0).tag($0) } }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            labeledControl("Stage") {
                TextField("Stage", text: $draft.stage, prompt: Text(existingStages.first ?? "例如 greeting"))
                    .textFieldStyle(.roundedBorder)
            }
            labeledControl("Contact") {
                TextField("Contact", text: $draft.contactText)
                    .textFieldStyle(.roundedBorder)
            }
            labeledControl("Source") {
                TextField("Source", text: $draft.sourceText)
                    .textFieldStyle(.roundedBorder)
            }
            followUpEditor
            readonlyField("Applied Date", draft.appliedDate)
            readonlyField("Last Updated", draft.originalLastUpdated)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var followUpEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Next Follow Up").font(.headline)
            Toggle("设置跟进日期", isOn: Binding(get: { draft.nextFollowUp != nil }, set: { enabled in draft.nextFollowUp = enabled ? (draft.nextFollowUp ?? DateOnly.string(from: .now)) : nil }))
            if draft.nextFollowUp != nil {
                DatePicker("日期", selection: Binding(get: { DateOnly.date(from: draft.nextFollowUp ?? "") ?? .now }, set: { draft.nextFollowUp = DateOnly.string(from: $0) }), displayedComponents: .date)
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
            DetailItem("工作地址", draft.posting.workplace.addressText),
            DetailItem("公司", draft.posting.company.name),
            DetailItem("公司简称", draft.posting.company.shortName),
            DetailItem("公司规模", draft.posting.company.sizeText),
            DetailItem("公司行业", draft.posting.company.industryText),
            DetailItem("融资信息", draft.posting.company.financingText),
            DetailItem("招聘人", recruiterText),
            DetailItem("原始招聘链接", draft.posting.metadata.sourceURL),
            DetailItem("抓取时间", draft.posting.metadata.extractedAt),
            DetailItem("来源标识", draft.postingOrigin)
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

    private func sectionTitle(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.title3).fontWeight(.semibold)
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func infoCell(_ item: DetailItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.label).font(.caption).foregroundStyle(.secondary)
            Text(item.value ?? "")
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func labeledControl<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.headline)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func readonlyField(_ label: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.headline)
            Text(value ?? "未提供").foregroundStyle(value == nil ? .tertiary : .primary)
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
                Text(event.date).font(.caption).foregroundStyle(.secondary)
                Text(event.type).fontWeight(.medium)
                if let detail = event.detail, !detail.isEmpty { Text(detail).textSelection(.enabled) }
                Text("source: \(event.source) · \(event.id)").font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isHovered && canDelete {
                Button(action: onMarkForDeletion) {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("删除记录")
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
                Button("删除记录", role: .destructive, action: onMarkForDeletion)
            }
        }
    }
}
