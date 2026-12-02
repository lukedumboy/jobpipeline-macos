import Foundation

struct RecentProject: Identifiable, Equatable {
    let id: UUID
    let url: URL?
    let isAvailable: Bool
}

struct ProjectBookmarkStore {
    private struct Entry: Codable, Equatable {
        let id: UUID
        var bookmark: Data
        var path: String?
        var identity: String?
    }

    private let defaultsKey = "jobPipeline.recentProjectBookmarks"
    private let legacyKey = "jobPipeline.projectBookmark"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func save(url: URL) throws {
        let data = try bookmark(for: url)
        let identity = Self.fileIdentity(at: url)
        var entries = readEntries()
        for index in entries.indices where entries[index].identity == nil {
            _ = refresh(&entries[index])
        }
        let id = entries.first(where: { identity != nil && identity == $0.identity })?.id ?? UUID()
        entries.removeAll { identity != nil && identity == $0.identity }
        entries.insert(Entry(id: id, bookmark: data, path: url.path(percentEncoded: false), identity: identity), at: 0)
        writeEntries(Array(entries.prefix(10)))
    }

    func resolve() throws -> URL? {
        guard let first = recentProjects().first else { return nil }
        guard first.isAvailable, let url = first.url else { throw ProjectError.inaccessibleProject }
        return url
    }

    func recentProjects() -> [RecentProject] {
        let original = readEntries()
        var entries = original
        let records = entries.indices.map { index in
            let url = refresh(&entries[index])
            return RecentProject(
                id: entries[index].id,
                url: url ?? entries[index].path.map { URL(fileURLWithPath: $0, isDirectory: true) },
                isAvailable: url != nil
            )
        }
        if entries != original { writeEntries(entries) }
        return records
    }

    func removeRecentProject(id: UUID) {
        writeEntries(readEntries().filter { $0.id != id })
    }

    private func refresh(_ entry: inout Entry) -> URL? {
        let resolved = resolvedURL(for: entry.bookmark)
        let fallback = entry.path.map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard let url = resolved?.url ?? fallback, resolved != nil || entry.identity != nil else { return nil }
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

        if entry.path == nil, !Self.isInTrash(url) { entry.path = url.path(percentEncoded: false) }
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              let identity = Self.fileIdentity(at: url), entry.identity == nil || entry.identity == identity else { return nil }
        entry.identity = identity
        guard !Self.isInTrash(url) else { return nil }
        entry.path = url.path(percentEncoded: false)
        guard Self.hasReadableStorage(at: url) else { return nil }
        if resolved?.stale != false, let refreshed = try? bookmark(for: url) { entry.bookmark = refreshed }
        return url
    }

    private func readEntries() -> [Entry] {
        if let data = defaults.data(forKey: defaultsKey),
           let entries = try? PropertyListDecoder().decode([Entry].self, from: data) { return entries }
        let history = defaults.array(forKey: defaultsKey) as? [Data]
        let legacy = defaults.data(forKey: legacyKey)
        let bookmarks = history ?? legacy.map { [$0] } ?? []
        let entries = Array(bookmarks.prefix(10)).map { data in
            // Bookmark metadata can retain the original path even when resolution fails.
            let path = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: data)?.path
            return Entry(id: UUID(), bookmark: data, path: path)
        }
        if history != nil || legacy != nil { writeEntries(entries) }
        return entries
    }

    private func writeEntries(_ entries: [Entry]) {
        guard let data = try? PropertyListEncoder().encode(entries) else { return }
        defaults.set(data, forKey: defaultsKey)
        defaults.removeObject(forKey: legacyKey)
    }

    private func resolvedURL(for data: Data) -> (url: URL, stale: Bool)? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        return (url, stale)
    }

    private func bookmark(for url: URL) throws -> Data {
        try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: [.pathKey], relativeTo: nil)
    }

    static func isInTrash(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL
        if path.pathComponents.contains(".Trash") || path.pathComponents.contains(".Trashes") { return true }
        let files = FileManager.default
        guard let trash = try? files.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: path, create: false) else { return false }
        var relationship = FileManager.URLRelationship.other
        try? files.getRelationship(&relationship, ofDirectoryAt: trash, toItemAt: path)
        return relationship == .contains || relationship == .same
    }

    static func fileIdentity(at url: URL) -> String? {
        let resolved = url.resolvingSymlinksInPath()
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolved.path(percentEncoded: false)),
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
        let volume = (try? resolved.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) ?? device.stringValue
        return "\(volume):\(inode):\((attributes[.creationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0)"
    }

    static func hasStorageMarker(at url: URL) -> Bool {
        let marker = url.appendingPathComponent("data/\(ProjectStorage.markerFileName)")
        return (try? marker.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private static func hasReadableStorage(at url: URL) -> Bool {
        guard hasStorageMarker(at: url), let storage = try? ProjectStorage.resolve(rootURL: url) else { return false }
        let database = url.appendingPathComponent("data/\(storage.databaseFile)")
        return (try? database.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            && FileManager.default.isReadableFile(atPath: database.path(percentEncoded: false))
    }
}
