import AppKit
import Combine
import CryptoKit
import SwiftUI

enum ProjectState {
    case noProject(message: String? = nil)
    case loading
    case loaded(JobProject)
    case failed(ProjectError)
}

enum ProjectWriteAccess: Equatable {
    case writable
    case readOnly
}

@MainActor
final class ProjectStore: ObservableObject {
    @Published private(set) var state: ProjectState = .loading
    @Published private(set) var reloadError: ProjectError?
    @Published private(set) var writeAccess: ProjectWriteAccess = .readOnly
    @Published private(set) var hasDeferredExternalChange = false

    private let loader = ProjectLoader()
    private let writer = ProjectWriter()
    private let applicationReader = ApplicationReadService()
    private let bookmarks = ProjectBookmarkStore()
    private var fileWatcher: ProjectFileWatcher?
    private var watcherReloadTask: Task<Void, Never>?
    private var lastLoadedSignature: ProjectDataSignature?
    private var hasUnsavedApplicationChanges = false
    private var isReloading = false
    private var scopedProjectURL: URL?

    init() {
        restoreLastProject()
    }

    func chooseProject() {
        chooseProject(title: "选择 Job Pipeline 项目", message: "选择包含 data 和 schema 文件夹的项目目录。")
    }

    func reauthorizeForWriting() {
        chooseProject(title: "重新授权编辑权限", message: "请重新选择当前 Job Pipeline 项目目录，以授予读取和写入 JSONL 的权限。")
    }

    private func chooseProject(title: String, message: String) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = "打开项目"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            loadProject(at: url, saveBookmark: true)
        }
    }

    func reload() {
        guard case let .loaded(project) = state else { return }
        reloadProject(at: project.rootURL)
    }

    func save(draft: ApplicationDraft, deletingEventIDs: Set<JobEvent.ID> = []) throws -> JobProject {
        guard case let .loaded(project) = state else { throw ProjectWriteError.applicationNotFound }
        guard writeAccess == .writable else { throw ProjectWriteError.permissionDenied }
        try writer.save(draft: draft, deletingEventIDs: deletingEventIDs, rootURL: project.rootURL)
        let reloaded = try loader.load(rootURL: project.rootURL)
        state = .loaded(reloaded)
        writeAccess = writeAccess(for: project.rootURL)
        lastLoadedSignature = ProjectDataSignature(rootURL: project.rootURL)
        hasDeferredExternalChange = false
        return reloaded
    }

    /// MCP creation still goes through the currently open, security-scoped
    /// project and the shared ProjectWriter. Refuse while a detail view owns a
    /// dirty draft so an external creation cannot force a reload that discards
    /// local edits.
    func createApplication(request: ApplicationCreationRequest) throws -> ApplicationCreationOutcome {
        guard case let .loaded(project) = state else { throw ProjectWriteError.applicationNotFound }
        guard writeAccess == .writable else { throw ProjectWriteError.permissionDenied }
        guard !hasUnsavedApplicationChanges else { throw ProjectWriteError.unsavedApplicationChanges }

        let outcome = try writer.create(request: request, rootURL: project.rootURL)
        if outcome.created {
            let reloaded = try loader.load(rootURL: project.rootURL)
            state = .loaded(reloaded)
            writeAccess = writeAccess(for: project.rootURL)
            lastLoadedSignature = ProjectDataSignature(rootURL: project.rootURL)
            hasDeferredExternalChange = false
        }
        return outcome
    }

    func updateApplication(request: ApplicationUpdateRequest) throws -> ApplicationUpdateOutcome {
        guard case let .loaded(project) = state else { throw ProjectWriteError.applicationNotFound }
        guard writeAccess == .writable else { throw ProjectWriteError.permissionDenied }
        guard !hasUnsavedApplicationChanges else { throw ProjectWriteError.unsavedApplicationChanges }
        let outcome = try writer.update(request: request, rootURL: project.rootURL)
        if outcome.updated {
            let reloaded = try loader.load(rootURL: project.rootURL)
            state = .loaded(reloaded)
            writeAccess = writeAccess(for: project.rootURL)
            lastLoadedSignature = ProjectDataSignature(rootURL: project.rootURL)
            hasDeferredExternalChange = false
        }
        return outcome
    }

    func searchApplications(request: ApplicationSearchRequest) throws -> ApplicationSearchResponse {
        guard case let .loaded(project) = state else { throw ApplicationReadError.noOpenProject }
        return applicationReader.search(project: project, request: request)
    }

    func application(id: String) throws -> ApplicationDetailResponse {
        guard case let .loaded(project) = state else { throw ApplicationReadError.noOpenProject }
        return try applicationReader.application(project: project, id: id)
    }

    /// A filesystem change never replaces a dirty draft. The editing view owns
    /// the draft and reports its state here so the store can defer its reload.
    func setHasUnsavedApplicationChanges(_ hasChanges: Bool) {
        hasUnsavedApplicationChanges = hasChanges
        if !hasChanges, hasDeferredExternalChange {
            scheduleWatcherReload()
        }
    }

    func discardChangesAndRefreshAfterExternalChange() {
        hasUnsavedApplicationChanges = false
        guard hasDeferredExternalChange else { return }
        reload()
    }

    func dismissReloadError() {
        reloadError = nil
    }

    private func restoreLastProject() {
        do {
            guard let url = try bookmarks.resolve() else {
                state = .noProject()
                return
            }
            loadProject(at: url, saveBookmark: false)
        } catch let error as ProjectError {
            state = .noProject(message: error.localizedDescription)
        } catch {
            state = .noProject(message: ProjectError.inaccessibleProject.localizedDescription)
        }
    }

    private func loadProject(at url: URL, saveBookmark: Bool) {
        stopWatchingProject()
        releaseSecurityScopedProject()
        state = .loading
        reloadError = nil
        let didAccess = url.startAccessingSecurityScopedResource()
        do {
            let project = try loader.load(rootURL: url)
            if saveBookmark { try bookmarks.save(url: url) }
            state = .loaded(project)
            writeAccess = writeAccess(for: url)
            lastLoadedSignature = ProjectDataSignature(rootURL: url)
            hasDeferredExternalChange = false
            if didAccess {
                // The directory descriptor needs the scope for its whole lifetime.
                scopedProjectURL = url
            }
            startWatchingProject(at: url)
        } catch let error as ProjectError {
            if didAccess { url.stopAccessingSecurityScopedResource() }
            state = .failed(error)
        } catch {
            if didAccess { url.stopAccessingSecurityScopedResource() }
            state = .failed(.unreadableFile(url.lastPathComponent))
        }
    }

    private func reloadProject(at url: URL) {
        guard !isReloading else { return }
        isReloading = true
        defer { isReloading = false }
        reloadError = nil
        do {
            state = .loaded(try loader.load(rootURL: url))
            writeAccess = writeAccess(for: url)
            lastLoadedSignature = ProjectDataSignature(rootURL: url)
            hasDeferredExternalChange = false
        } catch let error as ProjectError {
            // Preserve the last known-good project while an external writer is
            // midway through a replace or has produced invalid JSONL.
            reloadError = error
        } catch {
            reloadError = .unreadableFile(url.lastPathComponent)
        }
    }

    private func startWatchingProject(at rootURL: URL) {
        let watcher = ProjectFileWatcher(dataDirectoryURL: rootURL.appendingPathComponent("data")) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleFileSystemEvent(event)
            }
        }
        guard watcher.start() else { return }
        fileWatcher = watcher
    }

    private func stopWatchingProject() {
        watcherReloadTask?.cancel()
        watcherReloadTask = nil
        fileWatcher?.stop()
        fileWatcher = nil
        hasDeferredExternalChange = false
        hasUnsavedApplicationChanges = false
        lastLoadedSignature = nil
    }

    private func releaseSecurityScopedProject() {
        guard let scopedProjectURL else { return }
        scopedProjectURL.stopAccessingSecurityScopedResource()
        self.scopedProjectURL = nil
    }

    private func handleFileSystemEvent(_ event: DispatchSource.FileSystemEvent) {
        if event.contains(.rename) || event.contains(.delete) || event.contains(.revoke) {
            // A directory-level rename/delete invalidates its descriptor. Child
            // replacements do not, but restarting is safe in either case.
            _ = fileWatcher?.start()
        }
        scheduleWatcherReload()
    }

    private func scheduleWatcherReload() {
        watcherReloadTask?.cancel()
        watcherReloadTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(300))
            } catch {
                return
            }
            self?.reloadForObservedFileChange()
        }
    }

    private func reloadForObservedFileChange() {
        guard case let .loaded(project) = state, !isReloading else { return }
        let signature = ProjectDataSignature(rootURL: project.rootURL)
        guard signature != lastLoadedSignature else { return }
        guard !hasUnsavedApplicationChanges else {
            hasDeferredExternalChange = true
            return
        }
        reloadProject(at: project.rootURL)
    }

    deinit {
        watcherReloadTask?.cancel()
        fileWatcher?.stop()
        scopedProjectURL?.stopAccessingSecurityScopedResource()
    }

    private func writeAccess(for url: URL) -> ProjectWriteAccess {
        let data = url.appendingPathComponent("data")
        let applications = data.appendingPathComponent("applications.jsonl")
        let events = data.appendingPathComponent("events.jsonl")
        return FileManager.default.isWritableFile(atPath: data.path(percentEncoded: false))
            && FileManager.default.isWritableFile(atPath: applications.path(percentEncoded: false))
            && FileManager.default.isWritableFile(atPath: events.path(percentEncoded: false)) ? .writable : .readOnly
    }
}

private struct ProjectDataSignature: Equatable {
    let applications: SHA256.Digest
    let events: SHA256.Digest

    init?(rootURL: URL) {
        do {
            applications = SHA256.hash(data: try Data(contentsOf: rootURL.appendingPathComponent("data/applications.jsonl")))
            events = SHA256.hash(data: try Data(contentsOf: rootURL.appendingPathComponent("data/events.jsonl")))
        } catch {
            return nil
        }
    }
}
