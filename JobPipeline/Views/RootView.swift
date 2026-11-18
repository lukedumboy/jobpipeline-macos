import SwiftUI

struct RootView: View {
    @ObservedObject var store: ProjectStore
    @ObservedObject var mcpServerManager: MCPServerManager
    @ObservedObject var tunnelConfigurationStore: TunnelConfigurationStore
    @ObservedObject var tunnelManager: TunnelManager

    var body: some View {
        Group {
            switch store.state {
            case let .noProject(message):
                EmptyProjectView(message: message, chooseProject: store.chooseProject)
            case .loading:
                ProgressView("正在加载 Job Pipeline…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case let .failed(error):
                ProjectFailureView(error: error, chooseProject: store.chooseProject)
            case let .loaded(project):
                ProjectContentView(
                    project: project,
                    store: store,
                    mcpServerManager: mcpServerManager,
                    tunnelConfigurationStore: tunnelConfigurationStore,
                    tunnelManager: tunnelManager
                )
            }
        }
    }
}

private struct ProjectFailureView: View {
    let error: ProjectError
    let chooseProject: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("项目加载失败", systemImage: "exclamationmark.triangle")
        } description: {
            VStack(spacing: 6) {
                Text(error.localizedDescription)
                if let recovery = error.recoveryDescription {
                    Text(recovery).multilineTextAlignment(.leading)
                }
            }
        } actions: {
            Button("重新选择项目…", action: chooseProject)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
