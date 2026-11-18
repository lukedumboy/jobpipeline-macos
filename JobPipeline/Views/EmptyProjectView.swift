import SwiftUI

struct EmptyProjectView: View {
    let message: String?
    let chooseProject: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Job Pipeline", systemImage: "briefcase")
        } description: {
            Text(message ?? "尚未连接求职数据项目。")
        } actions: {
            Button("打开已有项目…", action: chooseProject)
                .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
