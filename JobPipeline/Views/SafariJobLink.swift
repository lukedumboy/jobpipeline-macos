import SwiftUI

struct SafariJobLink: View {
    let url: URL
    let page: ProjectPage

    @State private var lookup: Task<Void, Never>?
    @State private var notice: Notice?
    private let locator = SafariTabLocatorService()

    var body: some View {
        Button(action: locate) {
            Image(systemName: "arrow.up.right.square")
                .font(.body)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.blue)
        .help("safari.job.help")
        .accessibilityLabel("safari.job.help")
        .disabled(lookup != nil || notice != nil)
        .focusedSceneValue(\.locateJobInSafari, lookup == nil && notice == nil ? JobListCommandAction(page: page, perform: locate) : nil)
        .onChange(of: url) { _, _ in cancelLookup() }
        .onDisappear { cancelLookup() }
        .alert(item: $notice) { notice in
            switch notice {
            case let .confirmOpen(requestedURL):
                Alert(
                    title: Text("safari.open.title"),
                    message: Text("safari.open.message"),
                    primaryButton: .cancel(Text("action.cancel")),
                    secondaryButton: .default(Text("action.open")) {
                        Task {
                            do { try await locator.openInSafari(requestedURL) }
                            catch { self.notice = .failure(String(localized: "safari.open.failed")) }
                        }
                    }
                )
            case let .failure(message):
                Alert(title: Text("safari.locate.title"), message: Text(message), dismissButton: .default(Text("action.ok")))
            }
        }
    }

    private func locate() {
        guard lookup == nil, notice == nil else { return }
        let requestedURL = url
        lookup = Task {
            defer { if !Task.isCancelled { lookup = nil } }
            let result = await locator.locate(requestedURL)
            guard !Task.isCancelled else { return }
            switch result {
            case .matched: break
            case .notFound: notice = .confirmOpen(requestedURL)
            case .multipleMatches: notice = .failure(String(localized: "safari.locate.multiple"))
            case .permissionDenied: notice = .failure(String(localized: "safari.locate.permission"))
            case .timedOut: notice = .failure(String(localized: "safari.locate.timeout"))
            case .tabChanged: notice = .failure(String(localized: "safari.locate.changed"))
            case .activationFailed: notice = .failure(String(localized: "safari.locate.activationFailed"))
            case .unavailable: notice = .failure(String(localized: "safari.locate.unavailable"))
            }
        }
    }

    private func cancelLookup() {
        lookup?.cancel()
        lookup = nil
        notice = nil
    }

    private enum Notice: Identifiable {
        case confirmOpen(URL)
        case failure(String)

        var id: String {
            switch self {
            case let .confirmOpen(url): url.absoluteString
            case let .failure(message): message
            }
        }
    }
}
