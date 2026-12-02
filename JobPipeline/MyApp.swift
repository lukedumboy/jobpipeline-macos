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
    private let safariJobCaptureHotKeyManager = SafariJobCaptureHotKeyManager()

    func applicationDidFinishLaunching(_ notification: Notification) {
        safariJobCaptureHotKeyManager.register()
    }

    func applicationWillTerminate(_ notification: Notification) {
        safariJobCaptureHotKeyManager.unregister()
        tunnelManager?.stop()
        mcpServerManager?.stop()
    }
}

private struct SearchFieldFocusKey: FocusedValueKey {
    typealias Value = FocusState<Bool>.Binding
}

struct IPhoneCapturePreviewZoomActions {
    let showActualSize: () -> Void
    let fitToWindow: () -> Void
}

private struct IPhoneCapturePreviewZoomKey: FocusedValueKey {
    typealias Value = IPhoneCapturePreviewZoomActions
}

private struct ProjectPageSelectionKey: FocusedValueKey {
    typealias Value = Binding<ProjectPage?>
}

struct JobListCommandAction {
    let page: ProjectPage
    let perform: () -> Void
}

private struct SelectFirstJobKey: FocusedValueKey {
    typealias Value = JobListCommandAction
}

private struct LocateJobInSafariKey: FocusedValueKey {
    typealias Value = JobListCommandAction
}

enum ProjectFileAction {
    case new, open, close
}

private struct ProjectFileActionKey: FocusedValueKey {
    typealias Value = (ProjectFileAction) -> Void
}

extension FocusedValues {
    var projectFileAction: ((ProjectFileAction) -> Void)? {
        get { self[ProjectFileActionKey.self] }
        set { self[ProjectFileActionKey.self] = newValue }
    }


    var selectFirstJob: JobListCommandAction? {
        get { self[SelectFirstJobKey.self] }
        set { self[SelectFirstJobKey.self] = newValue }
    }

    var locateJobInSafari: JobListCommandAction? {
        get { self[LocateJobInSafariKey.self] }
        set { self[LocateJobInSafariKey.self] = newValue }
    }

    var jobPipelinePageSelection: Binding<ProjectPage?>? {
        get { self[ProjectPageSelectionKey.self] }
        set { self[ProjectPageSelectionKey.self] = newValue }
    }

    var jobPipelineSearchFieldFocus: FocusState<Bool>.Binding? {
        get { self[SearchFieldFocusKey.self] }
        set { self[SearchFieldFocusKey.self] = newValue }
    }

    var iPhoneCapturePreviewZoomActions: IPhoneCapturePreviewZoomActions? {
        get { self[IPhoneCapturePreviewZoomKey.self] }
        set { self[IPhoneCapturePreviewZoomKey.self] = newValue }
    }
}

private struct JobPipelineCommands: Commands {
    @ObservedObject var store: ProjectStore
    @FocusedValue(\.projectFileAction) private var projectFileAction
    @FocusedValue(\.jobPipelineSearchFieldFocus) private var searchFieldFocus
    @FocusedValue(\.jobPipelinePageSelection) private var pageSelection
    @FocusedValue(\.selectFirstJob) private var selectFirstJob
    @FocusedValue(\.locateJobInSafari) private var locateJobInSafari
    @FocusedValue(\.iPhoneCapturePreviewZoomActions) private var iPhoneCapturePreviewZoomActions

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("project.new") {
                if let projectFileAction { projectFileAction(.new) }
                else if !store.hasOpenProject { store.chooseNewProject() }
            }
            .disabled(store.hasOpenProject && projectFileAction == nil)
            Button("project.openExisting") {
                if let projectFileAction { projectFileAction(.open) }
                else if !store.hasOpenProject { store.chooseProject() }
            }
            .keyboardShortcut("o", modifiers: .command)
            .disabled(store.hasOpenProject && projectFileAction == nil)
            Button("project.close") { projectFileAction?(.close) }
                .disabled(!store.hasOpenProject || projectFileAction == nil)
        }
        CommandGroup(after: .textEditing) {
            Button("menu.find") {
                searchFieldFocus?.wrappedValue = true
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(searchFieldFocus == nil)
        }
        CommandMenu("menu.navigate") {
            ForEach(ProjectPage.allCases) { page in
                Button(page.title) {
                    pageSelection?.wrappedValue = page
                }
                .keyboardShortcut(page.navigationKey, modifiers: .command)
                .disabled(pageSelection == nil)
            }

            Divider()
            Button("menu.selectFirstJob") {
                activeAction(selectFirstJob)?.perform()
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(activeAction(selectFirstJob) == nil)

            Button("safari.job.help") {
                activeAction(locateJobInSafari)?.perform()
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(activeAction(locateJobInSafari) == nil)
        }
        CommandMenu("menu.preview") {
            Button("100%") {
                iPhoneCapturePreviewZoomActions?.showActualSize()
            }
            .disabled(iPhoneCapturePreviewZoomActions == nil)

            Button("preview.fit") {
                iPhoneCapturePreviewZoomActions?.fitToWindow()
            }
            .disabled(iPhoneCapturePreviewZoomActions == nil)
        }
    }

    private func activeAction(_ action: JobListCommandAction?) -> JobListCommandAction? {
        guard let action, pageSelection?.wrappedValue == action.page else { return nil }
        return action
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
    @StateObject private var nativeJobInboxBridge = NativeJobInboxBridge()
    @NSApplicationDelegateAdaptor(JobPipelineAppDelegate.self) private var appDelegate

    init() {
        let configurationStore = TunnelConfigurationStore()
        _tunnelConfigurationStore = StateObject(wrappedValue: configurationStore)
        _tunnelManager = StateObject(wrappedValue: TunnelManager(configurationStore: configurationStore))
    }

    var body: some Scene {
        Group {
            Window("JobPipeline", id: ProjectWindow.workspace.rawValue) {
                root(for: .workspace)
            }
            .defaultLaunchBehavior(store.hasOpenProject ? .presented : .suppressed)
            .restorationBehavior(.disabled)
            .defaultSize(width: 960, height: 620)
            .windowResizability(.contentMinSize)

            Window("welcome.title", id: ProjectWindow.welcome.rawValue) {
                root(for: .welcome)
            }
            .defaultLaunchBehavior(store.hasOpenProject ? .suppressed : .presented)
            .restorationBehavior(.disabled)
            .windowStyle(.hiddenTitleBar)
            .windowResizability(.contentSize)
        }
        .commands { JobPipelineCommands(store: store) }

        Settings {
            GeneralSettingsView()
        }
    }

    private func root(for window: ProjectWindow) -> some View {
        RootView(
            window: window,
            store: store,
            mcpServerManager: mcpServerManager,
            tunnelConfigurationStore: tunnelConfigurationStore,
            tunnelManager: tunnelManager
        )
        .task {
            appDelegate.mcpServerManager = mcpServerManager
            appDelegate.tunnelManager = tunnelManager
            serviceStartupCoordinator.startIfNeeded(
                mcpServerManager: mcpServerManager,
                tunnelConfigurationStore: tunnelConfigurationStore,
                tunnelManager: tunnelManager
            )
            safariMCPBridge.start(projectStore: store, bridgeToken: mcpServerManager.bridgeToken)
            nativeJobInboxBridge.start(projectStore: store)
        }
    }
}
