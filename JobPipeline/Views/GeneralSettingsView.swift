import AppKit
import SwiftUI

struct GeneralSettingsView: View {
    @State private var showOpenError = false

    var body: some View {
        Form {
            Section("settings.language") {
                Text("settings.language.supported")
                Text("settings.language.instructions")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("settings.language.open") {
                    Task { await openSystemSettings() }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .navigationTitle("settings.general")
        .alert("settings.language.openFailed", isPresented: $showOpenError) {
            Button("action.ok", role: .cancel) {}
        } message: {
            Text("settings.language.instructions")
        }
    }

    private func openSystemSettings() async {
        let workspace = NSWorkspace.shared
        guard let url = workspace.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") else {
            showOpenError = true
            return
        }
        do {
            _ = try await workspace.openApplication(at: url, configuration: .init())
        } catch {
            showOpenError = true
        }
    }
}
