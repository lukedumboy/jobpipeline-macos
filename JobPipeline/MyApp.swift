import Combine
import SwiftUI

@MainActor
final class AppServiceStartupCoordinator: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private var didStart = false
    private var automaticTunnelStartupTask: Task<Void, Never>?

    func startIfNeeded(
        mcpServerManager: MCPServerManager,
        tunnelConfigurationStore: TunnelConfigurationStore,
        tunnelManager: TunnelManager
    ) {
        guard !didStart else { return }
        didStart = true
        mcpServerManager.start()

        automaticTunnelStartupTask = Task { [weak self, weak mcpServerManager, weak tunnelConfigurationStore, weak tunnelManager] in
            guard let self, let mcpServerManager, let tunnelConfigurationStore, let tunnelManager else { return }
            tunnelConfigurationStore.refresh()
            guard tunnelConfigurationStore.storageError == nil, tunnelConfigurationStore.isConfigured else {
                self.automaticTunnelStartupTask = nil
                return
            }
            guard tunnelManager.allowsAutomaticStart else {
                self.automaticTunnelStartupTask = nil
                return
            }
            guard await self.waitForMCPServerReadiness(mcpServerManager) else {
                if tunnelManager.allowsAutomaticStart {
                    tunnelManager.recordAutomaticStartFailure("MCP Server 未就绪，Secure Tunnel 未自动启动。")
                }
                self.automaticTunnelStartupTask = nil
                return
            }
            guard tunnelManager.allowsAutomaticStart, case .stopped = tunnelManager.status else {
                self.automaticTunnelStartupTask = nil
                return
            }
            tunnelManager.start()
            self.automaticTunnelStartupTask = nil
        }
    }

    private func waitForMCPServerReadiness(_ manager: MCPServerManager) async -> Bool {
        for _ in 0..<30 {
            if case .running = manager.status { return true }
            switch manager.status {
            case .error, .portOccupied, .stopped:
                return false
            case .starting, .stopping, .running:
                break
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }
}

final class JobPipelineAppDelegate: NSObject, NSApplicationDelegate {
    weak var mcpServerManager: MCPServerManager?
    weak var tunnelManager: TunnelManager?
    func applicationWillTerminate(_ notification: Notification) {
        tunnelManager?.stop()
        mcpServerManager?.stop()
    }
}

private struct SearchFieldFocusKey: FocusedValueKey {
    typealias Value = FocusState<Bool>.Binding
}

extension FocusedValues {
    var jobPipelineSearchFieldFocus: FocusState<Bool>.Binding? {
        get { self[SearchFieldFocusKey.self] }
        set { self[SearchFieldFocusKey.self] = newValue }
    }
}

private struct JobPipelineCommands: Commands {
    @FocusedValue(\.jobPipelineSearchFieldFocus) private var searchFieldFocus

    var body: some Commands {
        CommandGroup(after: .textEditing) {
            Button("查找") {
                searchFieldFocus?.wrappedValue = true
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(searchFieldFocus == nil)
        }
    }
}

@main
struct JobPipelineApp: App {
    @StateObject private var store = ProjectStore()
    @StateObject private var safariMCPBridge = SafariMCPBridge()
    @StateObject private var mcpServerManager = MCPServerManager()
    @StateObject private var tunnelConfigurationStore: TunnelConfigurationStore
    @StateObject private var tunnelManager: TunnelManager
    @StateObject private var serviceStartupCoordinator = AppServiceStartupCoordinator()
    @NSApplicationDelegateAdaptor(JobPipelineAppDelegate.self) private var appDelegate

    init() {
        let configurationStore = TunnelConfigurationStore()
        _tunnelConfigurationStore = StateObject(wrappedValue: configurationStore)
        _tunnelManager = StateObject(wrappedValue: TunnelManager(configurationStore: configurationStore))
    }

    var body: some Scene {
        WindowGroup {
            RootView(
                store: store,
                mcpServerManager: mcpServerManager,
                tunnelConfigurationStore: tunnelConfigurationStore,
                tunnelManager: tunnelManager
            )
                .frame(minWidth: 960, minHeight: 620)
                .task {
                    appDelegate.mcpServerManager = mcpServerManager
                    appDelegate.tunnelManager = tunnelManager
                    serviceStartupCoordinator.startIfNeeded(
                        mcpServerManager: mcpServerManager,
                        tunnelConfigurationStore: tunnelConfigurationStore,
                        tunnelManager: tunnelManager
                    )
                    safariMCPBridge.start(projectStore: store, bridgeToken: mcpServerManager.bridgeToken)
                }
        }
        .windowStyle(.automatic)
        .commands {
            JobPipelineCommands()
        }
    }
}
