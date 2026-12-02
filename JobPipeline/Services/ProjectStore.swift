import AppKit
import Combine
import CryptoKit
import GRDB
import SwiftUI

enum ProjectState {
    case noProject
    case loading
    case loaded(JobProject)
    case failed(ProjectError)
}

enum ProjectWriteAccess: Equatable {
    case writable
    case readOnly
    case unavailable
}

enum InboxWriteAvailability: Equatable {
    case writable
    case noOpenProject
    case readOnly
    case unavailable
}

@MainActor
final class ProjectStore: ObservableObject {
    @Published private(set) var state: ProjectState = .loading
    @Published private(set) var reloadError: ProjectError?
    @Published private(set) var projectCreationError: String?
    @Published private(set) var writeAccess: ProjectWriteAccess = .readOnly
    @Published private(set) var hasDeferredExternalChange = false
    @Published private(set) var careerDocumentWorkspace = UUID()
    @Published private(set) var careerDocumentsChange = UUID()


    // Replay covers the lifetime of this App process, including reopening a project.
    private var careerDocumentCreations: [String: [String: (digest: SHA256.Digest, document: CareerDocument)]] = [:]

    private let applicationReader = ApplicationReadService()
    private let inboxReader = InboxReadService()
    let inboxHistoryCache = InboxHistoryCache()
    private let careerContextReader = CareerContextReadService()
    private let bookmarks: ProjectBookmarkStore
    private var hasUnsavedApplicationChanges = false
    private var isReloading = false
    private var isChoosingNewProject = false
    private var scopedProjectURL: URL?
    private var storage: SQLiteProjectStorageConfiguration?
    private var sqliteDatabase: ProjectDatabase?
    private var sqliteRepository: SQLiteProjectRepository?
    private var sqliteDataVersion: Int?
    private var workspaceIdentity: WorkspaceIdentity?
    private struct WorkspaceIdentity: Equatable {
        let directory: String
        let database: String
        let resolvedRoot: String
        let resolvedDatabase: String
    }

    private var sqliteRefreshTask: Task<Void, Never>?
    init(bookmarks: ProjectBookmarkStore = .init()) {
        self.bookmarks = bookmarks
        restoreLastProject()
    }

    /// The optional access URL is the directory granted by a directory picker.
    func createProject(at rootURL: URL, accessURL: URL? = nil) throws {
        guard !hasUnsavedApplicationChanges else { throw ProjectWriteError.unsavedApplicationChanges }
        let scopeURL = accessURL ?? rootURL
        let didAccess = scopeURL.startAccessingSecurityScopedResource()
        defer { if didAccess { scopeURL.stopAccessingSecurityScopedResource() } }

        try ProjectStorage.initialize(rootURL: rootURL) {
            try loadProject(at: rootURL, saveBookmark: true, accessURL: scopeURL).get()
        }
    }

    func chooseNewProject() {
        guard !hasUnsavedApplicationChanges, !isChoosingNewProject else { return }
        isChoosingNewProject = true
        defer { isChoosingNewProject = false }
        let panel = NSSavePanel()
        panel.title = String(localized: "welcome.create")
        panel.prompt = String(localized: "welcome.create.confirm")
        panel.nameFieldStringValue = String(localized: "welcome.create.defaultName")
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            try createProject(at: url)
        } catch {
            projectCreationError = (error as? ProjectWriteError)?.displayMessage
                ?? (error as? ProjectDatabaseError)?.displayMessage
                ?? error.localizedDescription
        }
    }

    func dismissProjectCreationError() {
        projectCreationError = nil
    }

    var hasOpenProject: Bool {
        if case .loaded = state { return true }
        return false
    }

    @discardableResult
    func closeProject(discardingChanges: Bool = false) -> Bool {
        guard hasOpenProject, discardingChanges || !hasUnsavedApplicationChanges else { return false }
        stopObservingSQLiteChanges()
        closeSQLiteProject()
        releaseSecurityScopedProject()
        reloadError = nil
        projectCreationError = nil
        writeAccess = .readOnly
        workspaceIdentity = nil
        state = .noProject
        return true
    }

    func recentProjects() -> [RecentProject] {
        bookmarks.recentProjects()
    }

    func removeRecentProject(id: UUID) {
        bookmarks.removeRecentProject(id: id)
    }

    func openRecentProject(id: UUID) {
        guard let recent = bookmarks.recentProjects().first(where: { $0.id == id }),
              recent.isAvailable, let url = recent.url else { return }
        openRecentProject(at: url)
    }

    func openRecentProject(at url: URL) {
        guard !hasUnsavedApplicationChanges else { return }
        loadProject(at: url, saveBookmark: true)
    }

    func chooseProject() {
        chooseProject(title: String(localized: "project.panel.choose.title"), message: String(localized: "project.panel.choose.message"))
    }

    func reauthorizeForWriting() {
        chooseProject(title: String(localized: "project.panel.authorize.title"), message: String(localized: "project.panel.authorize.message"))
    }

    private func chooseProject(title: String, message: String) {
        guard !hasUnsavedApplicationChanges else {
            projectCreationError = ProjectWriteError.unsavedApplicationChanges.displayMessage
            return
        }
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = String(localized: "project.panel.open")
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
        if writeAccess == .unavailable {
            recoverWorkspace(at: project.rootURL)
        } else if checkWorkspace(at: project.rootURL) {
            reloadProject(at: project.rootURL)
        }
    }

    func save(draft: ApplicationDraft, deletingEventIDs: Set<JobEvent.ID> = []) throws -> JobProject {
        guard case let .loaded(project) = state else { throw ProjectWriteError.applicationNotFound }
        try requireWritableWorkspace(at: project.rootURL)
        guard let sqliteRepository else { throw ProjectWriteError.writeFailed("SQLite 项目连接未打开") }
        do {
            _ = try sqliteRepository.save(draft: draft, deletingEventIDs: deletingEventIDs)
        } catch {
            throw projectWriteError(from: error)
        }
        return try reloadAfterLocalWrite(rootURL: project.rootURL)
    }

    /// Creation always targets the currently open, security-scoped project.
    /// Refuse while a detail view owns a dirty draft so an external creation
    /// cannot force a reload that discards local edits.
    func requireScoreStorageForMCP() throws {
        guard case let .loaded(project) = state else { throw ProjectWriteError.applicationNotFound }
        try requireWritableWorkspace(at: project.rootURL)
        guard let database = sqliteDatabase else { throw ProjectWriteError.writeFailed("SQLite 项目连接未打开") }
        let available = try database.queue.read { db in try db.columns(in: "applications").contains { $0.name == "match_score" } }
        guard available else { throw ProjectWriteError.invalidData("migration_required: 评分数据库尚未升级至 v5") }
    }

    func createApplication(request: ApplicationCreationRequest) throws -> ApplicationCreationOutcome {
        guard case let .loaded(project) = state else { throw ProjectWriteError.applicationNotFound }
        try requireWritableWorkspace(at: project.rootURL)
        guard !hasUnsavedApplicationChanges else { throw ProjectWriteError.unsavedApplicationChanges }

        let outcome: ApplicationCreationOutcome
        guard let sqliteRepository else { throw ProjectWriteError.writeFailed("SQLite 项目连接未打开") }
        do {
            let created = try sqliteRepository.createApplication(SQLiteApplicationCreateRequest(
                postingOrigin: "boss_capture",
                posting: request.posting,
                assessment: request.assessment,
                tracking: ApplicationTracking(
                    status: request.tracking.status, stage: request.tracking.stage, priority: request.tracking.priority,
                    appliedDate: request.tracking.appliedDate, lastUpdated: nil,
                    nextFollowUp: request.tracking.nextFollowUp, contactText: request.tracking.contactText,
                    sourceText: request.tracking.sourceText
                ),
                event: request.event
            ))
            outcome = ApplicationCreationOutcome(
                created: created.created, applicationID: created.applicationID, eventID: created.eventID,
                status: created.created ? request.tracking.status : applicationStatus(id: created.applicationID),
                similarApplicationIDs: created.similarApplicationIDs
            )
        } catch {
            throw projectWriteError(from: error)
        }
        if outcome.created {
            _ = try reloadAfterLocalWrite(rootURL: project.rootURL)
        }
        return outcome
    }

    func updateApplication(request: ApplicationUpdateRequest) throws -> ApplicationUpdateOutcome {
        guard case let .loaded(project) = state else { throw ProjectWriteError.applicationNotFound }
        try requireWritableWorkspace(at: project.rootURL)
        guard !hasUnsavedApplicationChanges else { throw ProjectWriteError.unsavedApplicationChanges }
        let outcome: ApplicationUpdateOutcome
        guard let sqliteRepository else { throw ProjectWriteError.writeFailed("SQLite 项目连接未打开") }
        do {
            outcome = try sqliteRepository.update(request: request)
        } catch {
            throw projectWriteError(from: error)
        }
        if outcome.updated {
            _ = try reloadAfterLocalWrite(rootURL: project.rootURL)
        }
        return outcome
    }

    func convertInboxToApplication(request: InboxApplicationConversionRequest) throws -> SQLiteInboxConversionOutcome {
        guard case let .loaded(project) = state else { throw ProjectWriteError.applicationNotFound }
        try requireWritableWorkspace(at: project.rootURL)
        guard !hasUnsavedApplicationChanges else { throw ProjectWriteError.unsavedApplicationChanges }
        guard request.expectedProjectID == ProjectIdentity.identifier(for: project.rootURL) else {
            throw ProjectWriteError.invalidData("expected_project_id 与当前项目不一致，或未提供。")
        }
        guard let sqliteRepository else { throw ProjectWriteError.writeFailed("SQLite 项目连接未打开") }
        do {
            let outcome = try sqliteRepository.convertInboxToApplication(try request.repositoryRequest())
            if outcome.status == .created {
                _ = try reloadAfterLocalWrite(rootURL: project.rootURL)
            }
            return outcome
        } catch {
            throw projectWriteError(from: error)
        }
    }

    /// MCP bulk deletion is SQLite-only. It uses a caller-provided project
    /// identity and per-item revisions, then reloads the in-memory snapshot
    /// once after the repository's all-or-nothing transaction commits.
    func deleteInboxItems(request: InboxBulkDeletionRequest) throws -> SQLiteInboxBulkDeletionOutcome {
        guard case let .loaded(project) = state else { throw ProjectWriteError.applicationNotFound }
        try requireWritableWorkspace(at: project.rootURL)
        guard !hasUnsavedApplicationChanges else { throw ProjectWriteError.unsavedApplicationChanges }
        try Self.validateExpectedProjectID(request.expectedProjectID, rootURL: project.rootURL)
        guard let sqliteRepository else { throw ProjectWriteError.writeFailed("SQLite 项目连接未打开") }

        do {
            let outcome = try sqliteRepository.deleteInboxItems(request.items)
            _ = try reloadAfterLocalWrite(rootURL: project.rootURL)
            return outcome
        } catch {
            throw projectWriteError(from: error)
        }
    }

    struct MCPProjectMetadata: Codable {
        let projectID: String?
        let projectStatus: String
        enum CodingKeys: String, CodingKey { case projectID = "project_id", projectStatus = "project_status" }
    }

    func mcpProjectMetadata() -> MCPProjectMetadata {
        guard case let .loaded(project) = state else { return .init(projectID: nil, projectStatus: "no_open_project") }
        guard checkWorkspace(at: project.rootURL) else { return .init(projectID: nil, projectStatus: "workspace_unavailable") }
        return .init(projectID: ProjectIdentity.identifier(for: project.rootURL), projectStatus: "open")
    }

    func replaceApplicationPosting(request: ApplicationPostingReplacementRequest) throws -> ApplicationPostingReplacementOutcome {
        guard case let .loaded(project) = state else { throw ProjectWriteError.applicationNotFound }
        try requireWritableWorkspace(at: project.rootURL)
        guard !hasUnsavedApplicationChanges else { throw ProjectWriteError.unsavedApplicationChanges }
        try Self.validateExpectedProjectID(request.expectedProjectID, rootURL: project.rootURL)
        guard let sqliteRepository else { throw ProjectWriteError.writeFailed("SQLite 项目连接未打开") }
        let outcome = try sqliteRepository.replaceApplicationPosting(request)
        if !outcome.idempotentReplay { _ = try reloadAfterLocalWrite(rootURL: project.rootURL) }
        return outcome
    }

    func deleteApplicationEvent(request: EventDeletionRequest) throws -> EventDeletionOutcome {
        guard case let .loaded(project) = state else { throw ProjectWriteError.applicationNotFound }
        try requireWritableWorkspace(at: project.rootURL)
        guard !hasUnsavedApplicationChanges else { throw ProjectWriteError.unsavedApplicationChanges }
        try Self.validateExpectedProjectID(request.expectedProjectID, rootURL: project.rootURL)
        guard let sqliteRepository else { throw ProjectWriteError.writeFailed("SQLite 项目连接未打开") }
        let outcome = try sqliteRepository.deleteApplicationEvent(request)
        if !outcome.idempotentReplay { _ = try reloadAfterLocalWrite(rootURL: project.rootURL) }
        return outcome
    }

    func updateInboxStatuses(request: InboxStatusUpdateRequest) throws -> InboxStatusUpdateOutcome {
        guard case let .loaded(project) = state else { throw ProjectWriteError.applicationNotFound }
        try requireWritableWorkspace(at: project.rootURL)
        guard !hasUnsavedApplicationChanges else { throw ProjectWriteError.unsavedApplicationChanges }
        try Self.validateExpectedProjectID(request.expectedProjectID, rootURL: project.rootURL)
        guard let sqliteRepository else { throw ProjectWriteError.writeFailed("SQLite 项目连接未打开") }
        do {
            let outcome = try sqliteRepository.updateInboxStatuses(request.items)
            if outcome.updatedCount > 0 { _ = try reloadAfterLocalWrite(rootURL: project.rootURL) }
            return outcome
        } catch { throw projectWriteError(from: error) }
    }

    /// Initializes Career Context for the open project without overwriting an existing snapshot.
    func initializeCareerContext(request: CareerContextInitializationRequest) throws -> CareerContextInitializationOutcome {
        guard case let .loaded(project) = state else { throw ProjectWriteError.applicationNotFound }
        try requireWritableWorkspace(at: project.rootURL)
        guard !hasUnsavedApplicationChanges else { throw ProjectWriteError.unsavedApplicationChanges }
        try Self.validateCareerContextInitialization(
            writable: writeAccess == .writable,
            expectedProjectID: request.expectedProjectID,
            rootURL: project.rootURL
        )
        guard let sqliteDatabase else { throw ProjectWriteError.writeFailed("SQLite 项目连接未打开") }

        let outcome = try SQLiteCareerContextRepository(database: sqliteDatabase).initialize(request)
        if !outcome.idempotentReplay {
            _ = try reloadAfterLocalWrite(rootURL: project.rootURL)
        }
        return outcome
    }

    func patchCareerContext(
        expectedProjectID: String,
        request: CareerContextPatchRequest,
        communicationPolicy: CommunicationPolicy? = nil
    ) throws -> CareerContextPatchOutcome {
        guard case let .loaded(project) = state else { throw ProjectWriteError.applicationNotFound }
        try requireWritableWorkspace(at: project.rootURL)
        guard !hasUnsavedApplicationChanges else { throw ProjectWriteError.unsavedApplicationChanges }
        try Self.validateCareerContextInitialization(writable: writeAccess == .writable, expectedProjectID: expectedProjectID, rootURL: project.rootURL)
        guard let sqliteDatabase else { throw ProjectWriteError.writeFailed("SQLite 项目连接未打开") }
        let outcome = try SQLiteCareerContextRepository(database: sqliteDatabase).patch(request, communicationPolicy: communicationPolicy)
        if !outcome.idempotentReplay { _ = try reloadAfterLocalWrite(rootURL: project.rootURL) }
        return outcome
    }

    nonisolated static func validateExpectedProjectID(_ expectedProjectID: String, rootURL: URL) throws {
        guard expectedProjectID == ProjectIdentity.identifier(for: rootURL) else {
            throw ProjectWriteError.invalidData("expected_project_id 与当前项目不一致。")
        }
    }

    nonisolated static func validateCareerContextInitialization(
        writable: Bool,
        expectedProjectID: String,
        rootURL: URL
    ) throws {
        guard writable else { throw ProjectWriteError.permissionDenied }
        try validateExpectedProjectID(expectedProjectID, rootURL: rootURL)
    }

    func createInboxItem(request: InboxCreateRequest) throws -> InboxCreateOutcome {
        guard case let .loaded(project) = state else { throw InboxWriteError.permissionDenied }
        guard checkWorkspace(at: project.rootURL) else { throw InboxWriteError.writeFailed(ProjectError.workspaceUnavailable.localizedDescription) }
        guard writeAccess == .writable else { throw InboxWriteError.permissionDenied }
        let outcome: InboxCreateOutcome
        guard let sqliteRepository else { throw InboxWriteError.writeFailed("SQLite 项目连接未打开") }
        do {
            let capturedAt = request.capturedAt ?? ISO8601DateFormatter().string(from: Date())
            let created = try sqliteRepository.createInbox(SQLiteInboxCreateRequest(
                captureSource: request.captureSource, capturedAt: capturedAt,
                collectionStatus: request.collectionStatus, applicationID: request.applicationID,
                posting: request.posting
            ))
            outcome = InboxCreateOutcome(created: created.created, inboxID: created.inboxID, similarInboxIDs: created.similarInboxIDs, enrichedFields: created.enrichedFields, conflictingFields: created.conflictingFields)
        } catch {
            throw inboxWriteError(from: error)
        }
        if outcome.didMutate {
            if hasUnsavedApplicationChanges {
                hasDeferredExternalChange = true
            } else {
                _ = try reloadAfterLocalWrite(rootURL: project.rootURL)
            }
        }
        return outcome
    }

    var inboxWriteAvailability: InboxWriteAvailability {
        guard case let .loaded(project) = state else { return .noOpenProject }
        guard checkWorkspace(at: project.rootURL) else { return .unavailable }
        return writeAccess == .writable ? .writable : .readOnly
    }

    func deleteInboxItem(id: String) throws {
        guard case let .loaded(project) = state else { throw InboxWriteError.permissionDenied }
        guard checkWorkspace(at: project.rootURL) else { throw InboxWriteError.writeFailed(ProjectError.workspaceUnavailable.localizedDescription) }
        guard writeAccess == .writable else { throw InboxWriteError.permissionDenied }
        guard let sqliteRepository else { throw InboxWriteError.writeFailed("SQLite 项目连接未打开") }
        guard let item = project.inboxItems.first(where: { $0.id == id }) else { throw InboxWriteError.itemNotFound }
        do {
            try sqliteRepository.deleteInbox(id: id, expectedRevision: InboxRevision.value(for: item))
        } catch {
            throw inboxWriteError(from: error)
        }
        if hasUnsavedApplicationChanges {
            hasDeferredExternalChange = true
        } else {
            _ = try reloadAfterLocalWrite(rootURL: project.rootURL)
        }
    }

    func searchApplications(request: ApplicationSearchRequest) throws -> ApplicationSearchResponse {
        guard case let .loaded(project) = state else { throw ApplicationReadError.noOpenProject }
        return applicationReader.search(project: project, request: request)
    }

    func application(id: String) throws -> ApplicationDetailResponse {
        guard case let .loaded(project) = state else { throw ApplicationReadError.noOpenProject }
        return try applicationReader.application(project: project, id: id)
    }

    func listInboxItems(request: InboxListRequest) throws -> InboxListResponse {
        guard case let .loaded(project) = state else { throw InboxReadError.noOpenProject }
        inboxHistoryCache.prepare(.init(projectURL: project.rootURL, items: project.inboxItems, applications: project.applications))
        return inboxReader.list(project: project, request: request, resolveHistoryMatch: inboxHistoryCache.match(for:))
    }

    func inboxItem(id: String) throws -> InboxDetailResponse {
        guard case let .loaded(project) = state else { throw InboxReadError.noOpenProject }
        inboxHistoryCache.prepare(.init(projectURL: project.rootURL, items: project.inboxItems, applications: project.applications))
        return try inboxReader.item(project: project, id: id, resolveHistoryMatch: inboxHistoryCache.match(for:))
    }

    func careerContext() throws -> CareerContextReadResponse {
        guard case let .loaded(project) = state else { throw CareerContextReadError.noOpenProject }
        return try careerContextReader.context(project: project, database: sqliteDatabase)
    }

    func careerDocuments(workspace: UUID) throws -> [CareerDocumentSummary] {
        try careerDocumentRepository(workspace: workspace).list()
    }

    func careerDocument(id: String, workspace: UUID) throws -> CareerDocument {
        try careerDocumentRepository(workspace: workspace).document(id: id)
    }

    func createCareerDocuments(_ inputs: [CareerDocumentInput], workspace: UUID) throws -> [CareerDocument] {
        let created = try careerDocumentRepository(workspace: workspace, writing: true).create(inputs)
        careerDocumentsChange = UUID()
        return created
    }

    func updateCareerDocument(id: String, expectedRevision: String, input: CareerDocumentInput, workspace: UUID) throws -> CareerDocument {
        let updated = try careerDocumentRepository(workspace: workspace, writing: true)
            .update(id: id, expectedRevision: expectedRevision, input: input)
        careerDocumentsChange = UUID()
        return updated
    }

    func deleteCareerDocument(id: String, expectedRevision: String, workspace: UUID) throws {
        try careerDocumentRepository(workspace: workspace, writing: true).delete(id: id, expectedRevision: expectedRevision)
        careerDocumentsChange = UUID()
    }

    func performCareerDocumentMCPRequest(
        _ type: String, request: CareerDocumentMCPRequest
    ) throws -> CareerDocumentMCPResponse {
        guard case let .loaded(project) = state else { throw CareerDocumentMCPError.noOpenProject }
        let workspace = careerDocumentWorkspace
        let projectID = ProjectIdentity.identifier(for: project.rootURL)
        let writing = ["create_career_document", "update_career_document", "delete_career_document"].contains(type)
        if writing {
            guard let expectedProjectID = request.expectedProjectID else { throw CareerDocumentMCPError.validationError }
            do {
                try Self.validateExpectedProjectID(expectedProjectID, rootURL: project.rootURL)
            } catch {
                throw CareerDocumentMCPError.projectMismatch
            }
        }
        let repository = try careerDocumentRepository(workspace: workspace, writing: writing)
        var response = CareerDocumentMCPResponse(project_id: projectID)

        switch type {
        case "list_career_documents":
            let documents = try repository.list()
            response.total = documents.count
            response.documents = documents.map { .init($0) }
        case "create_career_document":
            guard let title = request.title, let markdown = request.markdown,
                  let key = request.idempotencyKey, !key.isEmpty else {
                throw CareerDocumentMCPError.validationError
            }
            let encoded = try JSONEncoder().encode([title, markdown])
            let digest = SHA256.hash(data: encoded)
            let document: CareerDocument
            if let previous = careerDocumentCreations[projectID]?[key] {
                guard previous.digest == digest else { throw CareerDocumentMCPError.idempotencyConflict }
                document = previous.document
            } else {
                document = try repository.create([.init(title: title, markdown: markdown)])[0]
                careerDocumentCreations[projectID, default: [:]][key] = (digest, document)
                careerDocumentsChange = UUID()
            }
            response.document = .init(document.summary, markdown: document.markdown)
        case "get_career_document", "update_career_document", "delete_career_document":
            guard let rawID = request.documentID, let id = UUID(uuidString: rawID)?.uuidString else {
                throw CareerDocumentMCPError.validationError
            }
            let current = try repository.document(id: id)
            if !writing {
                response.document = .init(current.summary, markdown: current.markdown)
                return response
            }

            guard let revision = request.expectedRevision, !revision.isEmpty else {
                throw CareerDocumentMCPError.validationError
            }
            guard revision == current.summary.revision else { throw CareerDocumentError.revisionConflict }
            if type == "delete_career_document" {
                try deleteCareerDocument(id: id, expectedRevision: revision, workspace: workspace)
                response.document_id = id
                response.deleted = true
            } else {
                guard let patch = request.patch, patch.title != nil || patch.markdown != nil else {
                    throw CareerDocumentMCPError.validationError
                }
                let input = CareerDocumentInput(title: patch.title ?? current.summary.title, markdown: patch.markdown ?? current.markdown)
                let updated = try updateCareerDocument(id: id, expectedRevision: revision, input: input, workspace: workspace)
                response.document = .init(updated.summary, markdown: updated.markdown)
            }
        default:
            throw CareerDocumentMCPError.validationError
        }
        return response
    }

    private func careerDocumentRepository(workspace: UUID, writing: Bool = false) throws -> SQLiteCareerDocumentRepository {
        guard workspace == careerDocumentWorkspace, case let .loaded(project) = state else {
            throw CareerDocumentError.workspaceChanged
        }
        guard checkWorkspace(at: project.rootURL), let sqliteDatabase else { throw ProjectError.workspaceUnavailable }
        if writing, writeAccess != .writable { throw ProjectWriteError.permissionDenied }
        return SQLiteCareerDocumentRepository(database: sqliteDatabase)
    }

    /// An external SQLite update never replaces a dirty draft. The editing view owns
    /// the draft and reports its state here so the store can defer its reload.
    func setHasUnsavedApplicationChanges(_ hasChanges: Bool) {
        hasUnsavedApplicationChanges = hasChanges
        if !hasChanges, hasDeferredExternalChange {
            reload()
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
        guard let url = try? bookmarks.resolve() else {
            state = .noProject
            return
        }
        if case .failure(.inaccessibleProject) = loadProject(at: url, saveBookmark: false) {
            state = .noProject
        }
    }

    @discardableResult
    private func loadProject(at url: URL, saveBookmark: Bool, accessURL: URL? = nil) -> Result<Void, ProjectError> {
        stopObservingSQLiteChanges()
        closeSQLiteProject()
        workspaceIdentity = nil
        releaseSecurityScopedProject()
        writeAccess = .readOnly
        state = .loading
        reloadError = nil
        let scopeURL = accessURL ?? url
        let didAccess = scopeURL.startAccessingSecurityScopedResource()
        do {
            guard !ProjectBookmarkStore.isInTrash(url), ProjectBookmarkStore.hasStorageMarker(at: url) else {
                throw ProjectError.inaccessibleProject
            }
            let storage = try ProjectStorage.resolve(rootURL: url)
            guard let identity = identity(at: url, storage: storage) else { throw ProjectError.inaccessibleProject }
            let project = try loadProjectSnapshot(at: url, storage: storage)
            if saveBookmark { try bookmarks.save(url: url) }
            careerDocumentWorkspace = UUID()
            careerDocumentsChange = UUID()
            state = .loaded(project)
            self.storage = storage
            workspaceIdentity = identity
            writeAccess = writeAccess(for: url, storage: storage)
            hasDeferredExternalChange = false
            if didAccess {
                // Keep the security scope open for the SQLite connection.
                scopedProjectURL = scopeURL
            }
            startObservingSQLiteChanges()
            return .success(())
        } catch let error as ProjectError {
            closeSQLiteProject()
            if didAccess { scopeURL.stopAccessingSecurityScopedResource() }
            state = .failed(error)
            return .failure(error)
        } catch {
            closeSQLiteProject()
            if didAccess { scopeURL.stopAccessingSecurityScopedResource() }
            let failure = ProjectError.unreadableFile(url.lastPathComponent)
            state = .failed(failure)
            return .failure(failure)
        }
    }

    private func reloadProject(at url: URL) {
        guard !isReloading else { return }
        isReloading = true
        defer { isReloading = false }
        reloadError = nil
        do {
            let storage = try ProjectStorage.resolve(rootURL: url)
            guard storage == self.storage else {
                throw ProjectError.storageConfiguration(String(localized: "error.workspace.storageChanged"))
            }
            state = .loaded(try loadProjectSnapshot(at: url, storage: storage))
            careerDocumentsChange = UUID()
            writeAccess = writeAccess(for: url, storage: storage)
            hasDeferredExternalChange = false
        } catch let error as ProjectError {
            reloadError = error
        } catch {
            reloadError = .unreadableFile(url.lastPathComponent)
        }
    }

    private func stopObservingSQLiteChanges() {
        hasDeferredExternalChange = false
        hasUnsavedApplicationChanges = false
        sqliteRefreshTask?.cancel()
        sqliteRefreshTask = nil
        sqliteDataVersion = nil
    }

    private func closeSQLiteProject() {
        disconnectSQLite()
        storage = nil
    }

    private func disconnectSQLite() {
        sqliteRepository = nil
        if let sqliteDatabase { try? sqliteDatabase.close() }
        sqliteDatabase = nil
        sqliteDataVersion = nil
    }

    private func releaseSecurityScopedProject() {
        guard let scopedProjectURL else { return }
        scopedProjectURL.stopAccessingSecurityScopedResource()
        self.scopedProjectURL = nil
    }

    private func startObservingSQLiteChanges() {
        sqliteRefreshTask?.cancel()
        sqliteDataVersion = try? sqliteDatabase?.dataVersion()
        sqliteRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.reloadForObservedSQLiteChange()
            }
        }
    }

    private func reloadForObservedSQLiteChange() {
        guard case let .loaded(project) = state, !isReloading else { return }
        if writeAccess == .unavailable {
            recoverWorkspace(at: project.rootURL)
            return
        }
        guard checkWorkspace(at: project.rootURL),
              let sqliteDatabase,
              let dataVersion = try? sqliteDatabase.dataVersion() else { return }
        guard sqliteDataVersion != dataVersion else { return }
        sqliteDataVersion = dataVersion
        careerDocumentsChange = UUID()
        guard !hasUnsavedApplicationChanges else {
            hasDeferredExternalChange = true
            return
        }
        reloadProject(at: project.rootURL)
    }

    private func identity(at rootURL: URL, storage: SQLiteProjectStorageConfiguration) -> WorkspaceIdentity? {
        let databaseURL = rootURL.appendingPathComponent("data/\(storage.databaseFile)")
        guard !ProjectBookmarkStore.isInTrash(rootURL), !ProjectBookmarkStore.isInTrash(databaseURL),
              (try? rootURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              (try? databaseURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isReadableFile(atPath: databaseURL.path(percentEncoded: false)),
              let directory = ProjectBookmarkStore.fileIdentity(at: rootURL),
              let database = ProjectBookmarkStore.fileIdentity(at: databaseURL) else { return nil }
        return WorkspaceIdentity(
            directory: directory, database: database,
            resolvedRoot: rootURL.resolvingSymlinksInPath().path(percentEncoded: false),
            resolvedDatabase: databaseURL.resolvingSymlinksInPath().path(percentEncoded: false)
        )
    }

    private func accessibleStorage(at rootURL: URL) -> SQLiteProjectStorageConfiguration? {
        guard let storage, let workspaceIdentity, ProjectBookmarkStore.hasStorageMarker(at: rootURL),
              (try? ProjectStorage.resolve(rootURL: rootURL)) == storage,
              identity(at: rootURL, storage: storage) == workspaceIdentity else { return nil }
        return storage
    }

    private func checkWorkspace(at rootURL: URL) -> Bool {
        guard writeAccess != .unavailable else { return false }
        guard let storage = accessibleStorage(at: rootURL), sqliteDatabase != nil else {
            disconnectSQLite()
            writeAccess = .unavailable
            reloadError = .workspaceUnavailable
            return false
        }
        let access = writeAccess(for: rootURL, storage: storage)
        if access != writeAccess { writeAccess = access }
        return true
    }

    private func requireWritableWorkspace(at rootURL: URL) throws {
        guard checkWorkspace(at: rootURL) else { throw ProjectWriteError.writeFailed(ProjectError.workspaceUnavailable.localizedDescription) }
        guard writeAccess == .writable else { throw ProjectWriteError.permissionDenied }
    }

    private func recoverWorkspace(at rootURL: URL) {
        guard let storage = accessibleStorage(at: rootURL) else { return }
        do {
            let project = try loadProjectSnapshot(at: rootURL, storage: storage)
            sqliteDataVersion = try sqliteDatabase?.dataVersion()
            careerDocumentsChange = UUID()
            if hasUnsavedApplicationChanges {
                hasDeferredExternalChange = true
            } else {
                state = .loaded(project)
                hasDeferredExternalChange = false
            }
            writeAccess = writeAccess(for: rootURL, storage: storage)
            if reloadError == .workspaceUnavailable { reloadError = nil }
        } catch {
            disconnectSQLite()
        }
    }

    @discardableResult
    private func reloadAfterLocalWrite(rootURL: URL) throws -> JobProject {
        guard let storage else { throw ProjectWriteError.writeFailed("项目存储未初始化") }
        let reloaded = try loadProjectSnapshot(at: rootURL, storage: storage)
        state = .loaded(reloaded)
        writeAccess = writeAccess(for: rootURL, storage: storage)
        sqliteDataVersion = try? sqliteDatabase?.dataVersion()
        hasDeferredExternalChange = false
        return reloaded
    }

    deinit {
        sqliteRefreshTask?.cancel()
        scopedProjectURL?.stopAccessingSecurityScopedResource()
    }

    private func loadProjectSnapshot(at rootURL: URL, storage configuration: SQLiteProjectStorageConfiguration) throws -> JobProject {
        let databaseURL = rootURL.appendingPathComponent("data/\(configuration.databaseFile)")
        if sqliteDatabase == nil {
            let database: ProjectDatabase
            do {
                database = try ProjectDatabase.openExisting(
                    url: databaseURL,
                    writable: isSQLiteWritable(rootURL: rootURL, configuration: configuration)
                )
            } catch {
                throw ProjectError.storageConfiguration((error as? ProjectDatabaseError)?.displayMessage ?? error.localizedDescription)
            }
            sqliteDatabase = database
            sqliteRepository = SQLiteProjectRepository(database: database)
        }
        guard let sqliteDatabase else { throw ProjectDatabaseError.missingDatabase }
        return try SQLiteProjectLoader().load(projectRootURL: rootURL, database: sqliteDatabase)
    }

    private func writeAccess(for url: URL, storage: SQLiteProjectStorageConfiguration) -> ProjectWriteAccess {
        sqliteDatabase?.isReadOnly == false && isSQLiteWritable(rootURL: url, configuration: storage) ? .writable : .readOnly
    }

    private func isSQLiteWritable(rootURL: URL, configuration: SQLiteProjectStorageConfiguration) -> Bool {
        let data = rootURL.appendingPathComponent("data")
        let database = data.appendingPathComponent(configuration.databaseFile)
        return FileManager.default.isWritableFile(atPath: data.path(percentEncoded: false))
            && FileManager.default.isWritableFile(atPath: database.path(percentEncoded: false))
    }

    private func applicationStatus(id: String) -> String? {
        try? sqliteRepository?.application(id: id).tracking.status
    }

    private func projectWriteError(from error: Error) -> ProjectWriteError {
        switch error {
        case SQLiteProjectRepositoryError.staleApplication: .staleApplication
        case SQLiteProjectRepositoryError.staleInbox: .staleApplication
        case SQLiteProjectRepositoryError.applicationNotFound: .applicationNotFound
        case let SQLiteProjectRepositoryError.inboxNotFound(id): .invalidData("指定 Inbox 不存在：\(id)")
        case let SQLiteProjectRepositoryError.conversionConflict(message): .invalidData(message)
        case let SQLiteProjectRepositoryError.invalidData(message): .invalidData(message)
        default: .databaseWriteFailed(error.localizedDescription)
        }
    }

    private func inboxWriteError(from error: Error) -> InboxWriteError {
        switch error {
        case SQLiteProjectRepositoryError.staleInbox: .staleInbox
        case SQLiteProjectRepositoryError.inboxNotFound: .itemNotFound
        case let SQLiteProjectRepositoryError.invalidData(message): .invalidData(message)
        default: .writeFailed(error.localizedDescription)
        }
    }
}
