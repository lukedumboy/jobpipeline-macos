import SwiftUI

enum ProjectPage: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case careerProfile = "Career Profile"
    case jobSearchStrategy = "Job Search Strategy"
    case inbox = "Job Inbox"
    case applications = "Applications"
    case events = "Events"
    case activity = "Activity"
    case iPhoneCapture = "iPhone Capture"
    case mcpServer = "MCP Server"
    case secureTunnel = "Secure Tunnel"

    var id: Self { self }

    var navigationKey: KeyEquivalent {
        switch self {
        case .overview: "1"
        case .careerProfile: "2"
        case .jobSearchStrategy: "0"
        case .inbox: "3"
        case .applications: "4"
        case .events: "5"
        case .activity: "6"
        case .iPhoneCapture: "7"
        case .mcpServer: "8"
        case .secureTunnel: "9"
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .overview: "page.overview"
        case .careerProfile: "page.careerProfile"
        case .jobSearchStrategy: "page.jobSearchStrategy"
        case .inbox: "page.inbox"
        case .applications: "page.applications"
        case .events: "page.events"
        case .activity: "page.activity"
        case .iPhoneCapture: "page.iPhoneCapture"
        case .mcpServer: "page.mcpServer"
        case .secureTunnel: "page.secureTunnel"
        }
    }
    var icon: String {
        switch self {
        case .overview: "rectangle.3.group"
        case .careerProfile: "person.crop.rectangle"
        case .jobSearchStrategy: "scope"
        case .inbox: "tray.full"
        case .applications: "briefcase"
        case .events: "calendar"
        case .activity: "chart.line.uptrend.xyaxis"
        case .iPhoneCapture: "iphone.gen3"
        case .mcpServer: "server.rack"
        case .secureTunnel: "lock.shield"
        }
    }
}

struct ProjectContentView: View {
    let project: JobProject
    @ObservedObject var store: ProjectStore
    @ObservedObject var mcpServerManager: MCPServerManager
    @ObservedObject var tunnelConfigurationStore: TunnelConfigurationStore
    @ObservedObject var tunnelManager: TunnelManager
    @State private var page: ProjectPage? = .overview
    @State private var hasUnsavedChanges = false
    @State private var externalSaveRequest: UUID?
    @State private var externalDiscardRequest: UUID?
    @State private var requestedApplicationID: JobApplication.ID?
    @State private var pendingAction: PendingAction?
    @State private var showUnsavedChangesConfirmation = false
    @State private var showExternalChangeConfirmation = false

    private enum PendingAction {
        case reload
        case file(ProjectFileAction)
        case closeUnavailableWorkspace
        case page(ProjectPage?)
    }

    var body: some View {
        NavigationSplitView {
            List(ProjectPage.allCases, selection: pageSelection) { item in
                Label(item.title, systemImage: item.icon).tag(item)
            }
            .navigationTitle("Job Pipeline")
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 3) {
                    Divider()
                    Text(project.displayName)
                        .font(.caption)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(String(
                        localized: "project.sidebar.counts",
                        defaultValue: "\(project.applications.count) Applications · \(project.events.count) Events · \(project.inboxItems.count) Inbox"
                    ))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(project.displayPath)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 300)
        } detail: {
            Group {
                switch page ?? .overview {
                case .overview:
                    OverviewView(project: project, now: .now)
                case .careerProfile:
                    CareerDocumentsView(
                        snapshot: project.careerContext, store: store, workspace: store.careerDocumentWorkspace,
                        hasUnsavedChanges: $hasUnsavedChanges,
                        externalSaveRequest: $externalSaveRequest,
                        externalDiscardRequest: $externalDiscardRequest,
                        onExternalSaveComplete: completeExternalSave
                    )
                    .id(store.careerDocumentWorkspace)
                case .jobSearchStrategy:
                    JobSearchStrategyView(snapshot: project.careerContext, store: store)
                case .inbox:
                    JobInboxView(
                        projectURL: project.rootURL,
                        items: project.inboxItems,
                        applications: project.applications,
                        store: store,
                        historyCache: store.inboxHistoryCache,
                        onOpenApplication: openHistoricalApplication
                    )
                case .applications:
                    ApplicationsView(
                        applications: project.applications,
                        events: project.events,
                        store: store,
                        hasUnsavedChanges: $hasUnsavedChanges,
                        externalSaveRequest: $externalSaveRequest,
                        externalDiscardRequest: $externalDiscardRequest,
                        requestedApplicationID: $requestedApplicationID,
                        onExternalSaveComplete: completeExternalSave
                    )
                case .events:
                    EventsView(events: project.events, applications: project.applications)
                case .activity:
                    ActivityView(project: project, now: .now)
                case .iPhoneCapture:
                    iPhoneCaptureView()
                case .mcpServer:
                    MCPServerView(manager: mcpServerManager)
                case .secureTunnel:
                    SecureTunnelView(configuration: tunnelConfigurationStore, manager: tunnelManager)
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("action.reload", systemImage: "arrow.clockwise") { request(.reload) }
                        .help("project.reload.help")
                    Button("project.change") { request(.file(.open)) }
                }
            }
            .alert(reloadAlertTitle, isPresented: Binding(
                get: { store.reloadError != nil },
                set: { if !$0 { store.dismissReloadError() } }
            ), presenting: store.reloadError) { error in
                Button("action.ok", role: .cancel) {
                    store.dismissReloadError()
                    if error == .workspaceUnavailable, store.writeAccess == .unavailable {
                        request(.closeUnavailableWorkspace)
                    }
                }
            } message: { error in
                Text(error.localizedDescription)
            }
        }
        .focusedSceneValue(
            \.jobPipelinePageSelection,
            showUnsavedChangesConfirmation || showExternalChangeConfirmation ? nil : pageSelection
        )
        .focusedSceneValue(\.projectFileAction, focusedProjectFileAction)
        .onChange(of: hasUnsavedChanges) { _, hasChanges in
            store.setHasUnsavedApplicationChanges(hasChanges)
        }
        .onChange(of: store.hasDeferredExternalChange) { _, hasDeferredChange in
            showExternalChangeConfirmation = hasDeferredChange && page == .applications
        }
        .onAppear {
            store.setHasUnsavedApplicationChanges(hasUnsavedChanges)
        }
        .confirmationDialog("draft.unsaved.title", isPresented: $showUnsavedChangesConfirmation) {
            Button("action.save") { externalSaveRequest = UUID() }
                .disabled(store.writeAccess != .writable)
            Button("action.discardChanges", role: .destructive) {
                if case .closeUnavailableWorkspace? = pendingAction, store.writeAccess != .unavailable {
                    pendingAction = nil
                    return
                }
                externalDiscardRequest = UUID()
                hasUnsavedChanges = false
                performPendingAction()
            }
            Button("action.cancel", role: .cancel) { pendingAction = nil }
        } message: {
            Text("draft.navigation.message")
        }
        .confirmationDialog("draft.external.title", isPresented: $showExternalChangeConfirmation) {
            Button("draft.external.discard", role: .destructive) {
                externalDiscardRequest = UUID()
                hasUnsavedChanges = false
                store.discardChangesAndRefreshAfterExternalChange()
            }
            Button("draft.external.keep") {}
        } message: {
            Text("draft.external.message")
        }
    }

    private var reloadAlertTitle: LocalizedStringKey {
        store.reloadError == .workspaceUnavailable ? "workspace.unavailable.short" : "project.reload.failed"
    }

    private var pageSelection: Binding<ProjectPage?> {
        Binding(get: { page }, set: { newPage in
            guard newPage != page else { return }
            if hasUnsavedChanges {
                pendingAction = .page(newPage)
                showUnsavedChangesConfirmation = true
            } else {
                page = newPage
            }
        })
    }

    private var focusedProjectFileAction: ((ProjectFileAction) -> Void)? {
        guard !showUnsavedChangesConfirmation, !showExternalChangeConfirmation else { return nil }
        return { request(.file($0)) }
    }

    private func request(_ action: PendingAction) {
        if hasUnsavedChanges {
            pendingAction = action
            showUnsavedChangesConfirmation = true
        } else {
            perform(action)
        }
    }

    private func completeExternalSave(_ succeeded: Bool) {
        guard succeeded else { return }
        hasUnsavedChanges = false
        performPendingAction()
    }

    private func openHistoricalApplication(_ applicationID: JobApplication.ID) {
        requestedApplicationID = applicationID
        request(.page(.applications))
    }

    private func performPendingAction() {
        guard let pendingAction else { return }
        self.pendingAction = nil
        perform(pendingAction, resolvedDraft: true)
    }

    private func perform(_ action: PendingAction, resolvedDraft: Bool = false) {
        switch action {
        case .reload: store.reload()
        case .file(.new):
            if resolvedDraft { store.setHasUnsavedApplicationChanges(false) }
            store.chooseNewProject()
        case .file(.open):
            if resolvedDraft { store.setHasUnsavedApplicationChanges(false) }
            store.chooseProject()
        case .file(.close): store.closeProject(discardingChanges: resolvedDraft)
        case .closeUnavailableWorkspace:
            guard store.writeAccess == .unavailable else { return }
            perform(.file(.close), resolvedDraft: resolvedDraft)
        case let .page(nextPage): page = nextPage
        }
    }
}
