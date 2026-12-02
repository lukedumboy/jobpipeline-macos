import AppKit
import SafariServices

@MainActor
struct SafariTabLocatorService {
    private static let safariBundleID = "com.apple.Safari"

    static func sourceURL(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              SafariJobTabIdentity(url: url) != nil else { return nil }
        return url
    }

    func locate(_ url: URL) async -> SafariTabLocatorIPC.Result {
        guard SafariJobTabIdentity(url: url) != nil else { return .unavailable }
        guard Self.safariURL != nil else { return .unavailable }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: Self.safariBundleID)
            .contains(where: { !$0.isTerminated }) else { return .notFound }
        guard let host = url.host, SafariJobTabIdentity.isBossHost(host) else { return .permissionDenied }
        guard let identifier = NativeSafariExtensionIdentifier.current(),
              let container = NativeJobInboxIPC.containerURL() else { return .unavailable }

        let id = UUID()
        let directory = SafariTabLocatorIPC.operationDirectory(id: id, in: container)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return .unavailable
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let deadline = Date().addingTimeInterval(SafariTabLocatorIPC.timeout)
        SFSafariApplication.dispatchMessage(
            withName: SafariTabLocatorIPC.messageName, toExtensionWithIdentifier: identifier,
            userInfo: ["operationID": id.uuidString, "url": url.absoluteString, "deadline": deadline.timeIntervalSince1970]
        ) { error in
            if error != nil { SafariTabLocatorIPC.write(.unavailable, to: directory) }
        }

        let resultURL = directory.appending(path: "result.json")
        while Date() < deadline, !Task.isCancelled {
            if let data = try? Data(contentsOf: resultURL) {
                return (try? JSONDecoder().decode(SafariTabLocatorIPC.Result.self, from: data)) ?? .unavailable
            }
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return .unavailable }
        }
        return .timedOut
    }

    private static var safariURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: safariBundleID)
    }

    func openInSafari(_ url: URL) async throws {
        guard let safariURL = Self.safariURL else { throw CocoaError(.fileNoSuchFile) }
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: safariURL, configuration: .init())
    }
}
