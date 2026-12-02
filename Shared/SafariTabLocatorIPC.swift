import Foundation

nonisolated enum SafariTabLocatorIPC {
    static let messageName = "jobPipeline.native.locateJobTab"
    static let timeout: TimeInterval = 10

    enum Result: String, Codable {
        case matched, notFound, multipleMatches, permissionDenied, tabChanged, activationFailed, timedOut, unavailable
    }

    static func operationDirectory(id: UUID, in container: URL) -> URL {
        container.appendingPathComponent("SafariTabLocator", isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func write(_ result: Result, to directory: URL) {
        guard let data = try? JSONEncoder().encode(result) else { return }
        try? data.write(to: directory.appendingPathComponent("result.json"), options: .atomic)
    }

    enum TabSearch<Tab> {
        case found(Tab)
        case failed(Result)
    }

    @MainActor
    static func firstMatchingTab<Window, Tab>(
        _ identity: SafariJobTabIdentity,
        windows: [Window],
        tabs: (Window) async -> [Tab],
        url: (Tab) async -> URL?,
        isCurrent: () -> Bool
    ) async -> TabSearch<Tab> {
        var unreadable = false
        for window in windows {
            guard isCurrent() else { return .failed(.timedOut) }
            for tab in await tabs(window) {
                guard isCurrent() else { return .failed(.timedOut) }
                guard let candidateURL = await url(tab) else {
                    unreadable = true
                    continue
                }
                if SafariJobTabIdentity(url: candidateURL) == identity {
                    return unreadable ? .failed(.permissionDenied) : .found(tab)
                }
            }
        }
        return .failed(unreadable ? .permissionDenied : .notFound)
    }
}

nonisolated enum SafariJobTabIdentity: Equatable {
    case bossJob(String)
    case normalizedURL(URL)

    init?(url: URL) {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil else { return nil }
        if let id = Self.bossJobID(url) {
            self = .bossJob(id)
            return
        }
        parts.scheme = scheme
        parts.host = host
        parts.fragment = nil
        if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) {
            parts.port = nil
        }
        if parts.path.isEmpty { parts.path = "/" }
        guard let normalized = parts.url else { return nil }
        self = .normalizedURL(normalized)
    }

    static func isBossHost(_ host: String) -> Bool {
        let host = host.lowercased()
        return host == "zhipin.com" || host.hasSuffix(".zhipin.com")
    }

    static func bossJobID(_ url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", let host = parts.host, isBossHost(host),
              parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443 else { return nil }
        let path = parts.percentEncodedPath
        let prefixes = ["/job_detail/", "/mpa/html/weijd/weijd-job/"]
        guard let prefix = prefixes.first(where: { path.hasPrefix($0) }) else { return nil }
        var id = String(path.dropFirst(prefix.count))
        if id.hasSuffix(".html") { id.removeLast(5) }
        guard id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else { return nil }
        return id
    }
}
