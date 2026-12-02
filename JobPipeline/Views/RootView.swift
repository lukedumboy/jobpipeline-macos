import AppKit
import SwiftUI

enum ProjectWindow: String {
    case workspace = "project-workspace"
    case welcome = "project-welcome"
}

struct RootView: View {
    let window: ProjectWindow
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var store: ProjectStore
    @ObservedObject var mcpServerManager: MCPServerManager
    @ObservedObject var tunnelConfigurationStore: TunnelConfigurationStore
    @ObservedObject var tunnelManager: TunnelManager

    var body: some View {
        Group {
            content
        }
        .background {
            let destination: ProjectWindow = store.hasOpenProject ? .workspace : .welcome
            ProjectWindowTransition(destination: destination == window ? nil : destination, openWindow: openWindow)
        }
        .alert("project.load.failed", isPresented: Binding(
            get: { store.projectCreationError != nil && (window == .workspace) == store.hasOpenProject },
            set: { if !$0 { store.dismissProjectCreationError() } }
        )) {
            Button("action.ok", role: .cancel) { store.dismissProjectCreationError() }
        } message: {
            Text(store.projectCreationError ?? "")
        }
    }

    @ViewBuilder
    private var content: some View {
        if window == .workspace, case let .loaded(project) = store.state {
            ProjectContentView(
                project: project,
                store: store,
                mcpServerManager: mcpServerManager,
                tunnelConfigurationStore: tunnelConfigurationStore,
                tunnelManager: tunnelManager
            )
            .frame(minWidth: 960, minHeight: 620)
        } else if window == .welcome {
            WelcomeProjectView(store: store)
        }
    }
}

/// Attached to each scene root so a transition can close the exact outgoing
/// window even when SwiftUI has already replaced that window's content.
private struct ProjectWindowTransition: NSViewRepresentable {
    let destination: ProjectWindow?
    let openWindow: OpenWindowAction

    func makeNSView(context: Context) -> WindowHost { WindowHost() }

    func updateNSView(_ view: WindowHost, context: Context) {
        view.destination = destination
        view.openWindow = openWindow
        view.scheduleTransition()
    }

    final class WindowHost: NSView {
        var destination: ProjectWindow?
        var openWindow: OpenWindowAction?
        private var transitionScheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleTransition()
        }

        func scheduleTransition() {
            guard let source = window, destination != nil, !transitionScheduled else { return }
            transitionScheduled = true
            // Run outside the representable update or initial window attachment.
            Task { @MainActor [weak self, weak source] in
                guard let self else { return }
                self.transitionScheduled = false
                guard let source, self.window === source, let destination = self.destination,
                      let openWindow = self.openWindow else { return }
                openWindow(id: destination.rawValue)
                source.close()
            }
        }
    }
}
