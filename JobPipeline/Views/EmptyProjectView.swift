import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct WelcomeProjectView: View {
    @ObservedObject var store: ProjectStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var isOperating = false
    @State private var recentProjects: [RecentProject] = []
    @State private var selectedProject: UUID?
    @FocusState private var isRecentListFocused: Bool
    @State private var isDropTarget = false
    @State private var isCloseHovered = false
    @State private var iconGlow = Color.accentColor
    @FocusState private var focusedAction: String?

    private var version: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return String(localized: "welcome.version", defaultValue: "Version \(version) (\(build))")
    }

    private var projectError: String? {
        switch store.state {
        case let .failed(error):
            return [error.localizedDescription, error.recoveryDescription].compactMap { $0 }.joined(separator: "\n")
        case .noProject, .loaded, .loading: return nil
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            welcomePane

            VStack(alignment: .leading, spacing: 8) {
                Text("welcome.recent")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 14)
                    .padding(.top, 18)
                if recentProjects.isEmpty {
                    Spacer(minLength: 0)
                    Text("welcome.noRecent")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                    Spacer(minLength: 0)
                } else {
                    List(recentProjects, selection: $selectedProject) { project in
                        recentProjectRow(project)
                    }
                    .listStyle(.sidebar)
                    .scrollContentBackground(.hidden)
                    .focused($isRecentListFocused)
                    .contextMenu(forSelectionType: UUID.self) { ids in
                        if ids.count == 1, let id = ids.first,
                           let project = recentProjects.first(where: { $0.id == id }) {
                            Button("action.open") { openRecentProject(id) }
                                .disabled(!project.isAvailable)
                            Button("welcome.recent.showInFinder") {
                                if let url = project.url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                            }
                            .disabled(!project.isAvailable)
                            Button("welcome.recent.remove") {
                                store.removeRecentProject(id: id)
                                refreshRecents()
                            }
                        }
                    } primaryAction: { ids in
                        if ids.count == 1, let id = ids.first { openRecentProject(id) }
                    }
                    .onKeyPress(.return) {
                        guard let selectedProject, !isOperating else { return .ignored }
                        openRecentProject(selectedProject)
                        return .handled
                    }
                }
            }
            .frame(width: 280)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .background {
                if colorScheme == .dark {
                    Color.black.opacity(0.075).background(.thickMaterial)
                } else {
                    Color.white.opacity(0.6).background(.regularMaterial)
                }
            }
        }
        .ignoresSafeArea(edges: .top)
        .frame(width: 740, height: 432)
        .background(WelcomeWindowChrome())
        .disabled(isOperating)
        .task {
            refreshRecents()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if !isOperating { refreshRecents() }
            }
        }
        .task(id: colorScheme) {
            if colorScheme == .dark {
                iconGlow = Self.dominantIconColor() ?? .accentColor
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !isOperating, urls.count == 1, let url = urls.first, url.isFileURL else { return false }
            let didAccess = url.startAccessingSecurityScopedResource()
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
            openProject(url)
            return true
        } isTargeted: { isDropTarget = $0 }
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
    }

    private var welcomePane: some View {
        VStack(spacing: 0) {
            Spacer().frame(height: 32)
            ZStack {
                if colorScheme == .dark {
                    RoundedRectangle(cornerRadius: 24)
                        .fill(iconGlow)
                        .frame(width: 104, height: 104)
                        .blur(radius: 64)
                        .opacity(0.5)
                }
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 128, height: 128)
                    .accessibilityHidden(true)
            }
            Text(verbatim: Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "JobPipeline")
                .font(.system(size: 36, weight: .bold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.5)
            Text(version)
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)

            Spacer().frame(height: 40)
            VStack(spacing: 6) {
                projectButton("welcome.create", icon: "plus.square", action: store.chooseNewProject)
                projectButton("welcome.open", icon: "folder", action: store.chooseProject)
                    .keyboardShortcut(isRecentListFocused ? nil : .defaultAction)
            }
            if let projectError {
                Label(projectError, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(projectError)
                    .textSelection(.enabled)
                    .padding(.top, 8)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 20)
        .padding(.horizontal, 56)
        .padding(.bottom, 16)
        .frame(width: 460)
        .frame(maxHeight: .infinity)
        .background {
            if colorScheme == .dark {
                Color.black.opacity(0.275).background(.ultraThickMaterial)
            } else {
                Color.white.background(.regularMaterial)
            }
        }
        .overlay(alignment: .topLeading) {
            Button {
                dismissWindow(id: ProjectWindow.welcome.rawValue)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .opacity(isCloseHovered ? 0.8 : 0.35)
            }
            .buttonStyle(.plain)
            .onHover { isCloseHovered = $0 }
            .accessibilityLabel("welcome.closeWindow")
            .padding(10)
        }
    }

    private func projectButton(_ title: LocalizedStringKey, icon: String, action: @escaping () -> Void) -> some View {
        Button { perform(action) } label: {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(WelcomeActionButtonStyle())
        .focused($focusedAction, equals: icon)
        .overlay {
            if focusedAction == icon {
                Capsule()
                    .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3)
                    .padding(-1)
                    .allowsHitTesting(false)
            }
        }
    }

    private static func dominantIconColor() -> Color? {
        let icon = NSApplication.shared.applicationIconImage
        guard let image = icon?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let bitmap = NSBitmapImageRep(cgImage: image)
        var counts: [UInt32: Int] = [:]
        for row in 0..<32 {
            for column in 0..<32 {
                let x = (2 * column + 1) * bitmap.pixelsWide / 64
                let y = (2 * row + 1) * bitmap.pixelsHigh / 64
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      color.alphaComponent > 0.5 else { continue }
                let red = UInt32(min(1, max(0, color.redComponent)) * 255)
                let green = UInt32(min(1, max(0, color.greenComponent)) * 255)
                let blue = UInt32(min(1, max(0, color.blueComponent)) * 255)
                guard max(red, green, blue) > 25, min(red, green, blue) < 230 else { continue }
                counts[(red << 16) | (green << 8) | blue, default: 0] += 1
            }
        }
        guard let result = counts.max(by: {
            $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value
        })?.key else { return nil }
        return Color(red: Double(result >> 16) / 255,
                     green: Double((result >> 8) & 255) / 255,
                     blue: Double(result & 255) / 255)
    }

    private func recentProjectRow(_ project: RecentProject) -> some View {
        let iconURL = project.isAvailable ? project.url : nil
        return HStack(spacing: 8) {
            Image(nsImage: iconURL.map { NSWorkspace.shared.icon(forFile: $0.path(percentEncoded: false)) }
                  ?? NSWorkspace.shared.icon(for: .folder))
                .resizable()
                .saturation(project.isAvailable ? 1 : 0)
                .opacity(project.isAvailable ? 1 : 0.5)
                .aspectRatio(contentMode: .fit)
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading) {
                Text(project.url?.lastPathComponent ?? String(localized: "workspace.unknown", defaultValue: "Unavailable Project"))
                    .strikethrough(!project.isAvailable)
                    .foregroundStyle(project.isAvailable ? Color.primary : Color.secondary)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(((project.url?.deletingLastPathComponent().path(percentEncoded: false) ?? "") as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .frame(height: 36)
        .contentShape(Rectangle())
        .help(project.url?.path(percentEncoded: false) ?? "")
        .tag(project.id)
    }

    private func refreshRecents() {
        let updated = store.recentProjects()
        if updated != recentProjects { recentProjects = updated }
        if let selectedProject, !updated.contains(where: { $0.id == selectedProject }) { self.selectedProject = nil }
    }

    private func openRecentProject(_ id: UUID) {
        guard recentProjects.contains(where: { $0.id == id && $0.isAvailable }) else { return }
        perform { store.openRecentProject(id: id) }
    }

    private func openProject(_ url: URL) {
        perform { store.openRecentProject(at: url) }
    }

    private func perform(_ action: () -> Void) {
        guard !isOperating else { return }
        isOperating = true
        defer { isOperating = false }
        action()
    }

}

private struct WelcomeActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(7)
            .frame(height: 36)
            .background(Color(nsColor: .labelColor).opacity(configuration.isPressed ? 0.1 : 0.05), in: Capsule())
            .contentShape(Capsule())
    }
}

private struct WelcomeWindowChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> ChromeView { ChromeView() }
    func updateNSView(_ view: ChromeView, context: Context) {}

    final class ChromeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.standardWindowButton(.closeButton)?.isHidden = true
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.backgroundColor = .clear
            window.isMovableByWindowBackground = true
        }
    }
}
