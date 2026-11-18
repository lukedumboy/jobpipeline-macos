import SwiftUI

private enum ProjectPage: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case applications = "Applications"
    case events = "Events"
    case activity = "Activity"
    case mcpServer = "MCP Server"
    case secureTunnel = "Secure Tunnel"

    var id: Self { self }
    var icon: String {
        switch self {
        case .overview: "rectangle.3.group"
        case .applications: "briefcase"
        case .events: "calendar"
        case .activity: "chart.line.uptrend.xyaxis"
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
    @State private var applicationHasUnsavedChanges = false
    @State private var externalSaveRequest: UUID?
    @State private var externalDiscardRequest: UUID?
    @State private var pendingAction: PendingAction?
    @State private var showUnsavedChangesConfirmation = false
    @State private var showExternalChangeConfirmation = false

    private enum PendingAction {
        case reload
        case chooseProject
        case page(ProjectPage?)
    }

    var body: some View {
        NavigationSplitView {
            List(ProjectPage.allCases, selection: pageSelection) { item in
                Label(item.rawValue, systemImage: item.icon).tag(item)
            }
            .navigationTitle("Job Pipeline")
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 3) {
                    Divider()
                    Text(project.displayName).font(.caption).fontWeight(.medium)
                    Text("\(project.applications.count) Applications · \(project.events.count) Events")
                        .font(.caption2).foregroundStyle(.secondary)
                    Text(project.displayPath)
                        .font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .padding(12)
            }
        } detail: {
            Group {
                switch page ?? .overview {
                case .overview:
                    OverviewView(project: project, now: .now)
                case .applications:
                    ApplicationsView(
                        applications: project.applications,
                        events: project.events,
                        store: store,
                        hasUnsavedChanges: $applicationHasUnsavedChanges,
                        externalSaveRequest: $externalSaveRequest,
                        externalDiscardRequest: $externalDiscardRequest,
                        onExternalSaveComplete: completeExternalSave
                    )
                case .events:
                    EventsView(events: project.events, applications: project.applications)
                case .activity:
                    ActivityView(project: project, now: .now)
                case .mcpServer:
                    MCPServerView(manager: mcpServerManager)
                case .secureTunnel:
                    SecureTunnelView(configuration: tunnelConfigurationStore, manager: tunnelManager)
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Reload", systemImage: "arrow.clockwise") { request(.reload) }
                        .help("重新验证并读取 JSONL（只读）")
                    Button("更换项目…") { request(.chooseProject) }
                }
            }
            .alert("重新加载失败", isPresented: Binding(
                get: { store.reloadError != nil },
                set: { if !$0 { store.dismissReloadError() } }
            )) {
                Button("好", role: .cancel) { store.dismissReloadError() }
            } message: {
                Text(store.reloadError?.localizedDescription ?? "未知错误")
            }
        }
        .onChange(of: applicationHasUnsavedChanges) { _, hasChanges in
            store.setHasUnsavedApplicationChanges(hasChanges)
        }
        .onChange(of: store.hasDeferredExternalChange) { _, hasDeferredChange in
            showExternalChangeConfirmation = hasDeferredChange
        }
        .onAppear {
            store.setHasUnsavedApplicationChanges(applicationHasUnsavedChanges)
        }
        .confirmationDialog("当前岗位有尚未保存的修改", isPresented: $showUnsavedChangesConfirmation) {
            Button("保存") { externalSaveRequest = UUID() }
            Button("放弃修改", role: .destructive) {
                externalDiscardRequest = UUID()
                applicationHasUnsavedChanges = false
                performPendingAction()
            }
            Button("取消", role: .cancel) { pendingAction = nil }
        } message: {
            Text("继续操作会丢失当前岗位的未保存修改。")
        }
        .confirmationDialog("外部数据已变更", isPresented: $showExternalChangeConfirmation) {
            Button("放弃本地修改并刷新", role: .destructive) {
                externalDiscardRequest = UUID()
                applicationHasUnsavedChanges = false
                store.discardChangesAndRefreshAfterExternalChange()
            }
            Button("继续编辑") {}
        } message: {
            Text("检测到 JSONL 文件已被外部程序修改。为保护当前草稿，自动刷新已暂停；保存时仍会进行版本检查。")
        }
    }

    private var pageSelection: Binding<ProjectPage?> {
        Binding(get: { page }, set: { newPage in
            guard newPage != page else { return }
            if applicationHasUnsavedChanges && page == .applications {
                pendingAction = .page(newPage)
                showUnsavedChangesConfirmation = true
            } else {
                page = newPage
            }
        })
    }

    private func request(_ action: PendingAction) {
        if applicationHasUnsavedChanges {
            pendingAction = action
            showUnsavedChangesConfirmation = true
        } else {
            perform(action)
        }
    }

    private func completeExternalSave(_ succeeded: Bool) {
        guard succeeded else { return }
        applicationHasUnsavedChanges = false
        performPendingAction()
    }

    private func performPendingAction() {
        guard let pendingAction else { return }
        self.pendingAction = nil
        perform(pendingAction)
    }

    private func perform(_ action: PendingAction) {
        switch action {
        case .reload: store.reload()
        case .chooseProject: store.chooseProject()
        case let .page(nextPage): page = nextPage
        }
    }
}
