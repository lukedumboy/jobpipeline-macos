import Foundation

struct ProjectBookmarkStore {
    private let defaultsKey = "jobPipeline.projectBookmark"

    func save(url: URL) throws {
        let data = try url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }

    func resolve() throws -> URL? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return nil }
        var stale = false
        do {
            let url = try URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
            if stale { try save(url: url) }
            return url
        } catch {
            clear()
            throw ProjectError.inaccessibleProject
        }
    }

    func clear() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }
}
