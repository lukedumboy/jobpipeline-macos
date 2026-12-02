import Foundation
import GRDB

/// Command-line fixture test, matching the repository's existing standalone
/// fixture-test style. It only creates SQLite files inside a copied fixture.
@main
struct SQLiteMigrationFixtureTest {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 || CommandLine.arguments.count == 4 else {
            throw SQLiteFixtureFailure("Expected the Application Schema v2 fixture path.")
        }

        let fixture = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        if CommandLine.arguments.count == 4 {
            guard ["--create-sqlite-project", "--migrate-jsonl-project"].contains(CommandLine.arguments[2]) else {
                throw SQLiteFixtureFailure("Unknown fixture command.")
            }
            let destination = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
            if CommandLine.arguments[2] == "--create-sqlite-project" {
                try createSQLiteProjectFixture(from: fixture, destination: destination)
            } else {
                try createMigratedSQLiteProjectFixture(from: fixture, destination: destination)
            }
            return
        }
        try await verifyWorkspaceInitialization()
        try verifyRecentProjects()

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("JobPipeline-sqlite-fixture-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.copyItem(at: fixture, to: scratch)

        let posting = try addUnknownPostingFields(to: scratch)
        let inbox = JobInboxItem(schemaVersion: "1.0", id: "inbox_0001", captureSource: .safariDOM,
                                capturedAt: "2026-11-20T03:46:32.123Z", collectionStatus: .collected,
                                applicationID: "app_9001", posting: posting)
        var inboxJSON = try JSONEncoder().encode(inbox)
        inboxJSON.append(0x0A)
        try inboxJSON.write(to: scratch.appendingPathComponent("data/inbox.jsonl"))
        try addUnknownPostingFields(toInbox: scratch, id: inbox.id)

        let expected = try ProjectLoader().load(rootURL: scratch)
        let databaseURL = scratch.appendingPathComponent("data/jobpipeline.sqlite")
        let importer = JSONLProjectImporter()
        let database = try importer.import(projectRootURL: scratch, databaseURL: databaseURL)
        defer { try? database.close() }

        try require(FileManager.default.fileExists(atPath: databaseURL.path), "SQLite database was not created.")
        try database.checkIntegrity()
        try verifyRawPostingExtensions(database: database)

        let roundTripped = try SQLiteProjectLoader().load(projectRootURL: scratch, databaseURL: databaseURL)
        try assertEquivalent(expected, roundTripped)

        // Reopen after close to prove committed data is not held only in memory.
        try database.close()
        let reopened = try SQLiteProjectLoader().load(projectRootURL: scratch, databaseURL: databaseURL)
        try assertEquivalent(expected, reopened)

        try verifyRepositoryWrites(databaseURL: databaseURL)
        try verifyJSONLToSQLiteMigration(fixture: fixture)
        try verifySQLiteStorageRouting(fixture: fixture)
        try verifyCareerContextInitializationGuards()
        try verifyMissingInboxCompatibility(fixture: fixture)
        print("SQLite migration fixture tests passed")
    }

    private static func verifyRecentProjects() throws {
        let files = FileManager.default
        let nonce = UUID().uuidString
        let root = files.temporaryDirectory.appendingPathComponent("JobPipeline-Recents-\(nonce)", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let suite = "JobPipeline-RecentsFixture-\(nonce)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProjectBookmarkStore(defaults: defaults)
        let urls = try (0..<12).map { index -> URL in
            let url = root.appendingPathComponent("Project \(index)", isDirectory: true)
            try ProjectStorage.initialize(rootURL: url) {}
            return url
        }

        defaults.set(try urls[0].bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil),
                     forKey: "jobPipeline.projectBookmark")
        let first = try store.resolve()
        try require(first?.lastPathComponent == urls[0].lastPathComponent &&
                    defaults.object(forKey: "jobPipeline.projectBookmark") == nil,
                    "Legacy bookmark did not migrate or restore.")

        let arrayBookmark = try urls[1].bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: [.pathKey], relativeTo: nil)
        defaults.set([arrayBookmark, Data([0])], forKey: "jobPipeline.recentProjectBookmarks")
        let migratedArray = store.recentProjects()
        try require(migratedArray.count == 2 && migratedArray[0].isAvailable && !migratedArray[1].isAvailable,
                    "Legacy bookmark array did not preserve its unresolved record.")
        let invalidID = migratedArray[1].id
        try store.save(url: urls[0])
        try require(store.recentProjects().contains { $0.id == invalidID && !$0.isAvailable },
                    "Saving a new recent project removed the unresolved record.")
        store.removeRecentProject(id: invalidID)
        for url in urls.dropFirst() { try store.save(url: url) }
        let limit = store.recentProjects().compactMap { $0.url?.lastPathComponent }
        try require(limit == urls.suffix(10).reversed().map(\.lastPathComponent), "Recent order or ten-item bound failed.")
        try store.save(url: urls[5])
        let reordered = store.recentProjects().compactMap { $0.url?.lastPathComponent }
        try require(reordered.first == urls[5].lastPathComponent &&
                    reordered.count == 10 && Set(reordered).count == 10, "Reopening did not deduplicate and promote the project.")
        guard let savedID = store.recentProjects().first?.id else { throw SQLiteFixtureFailure("Missing recent record.") }
        store.removeRecentProject(id: savedID)
        try require(files.fileExists(atPath: urls[5].path), "Removing a recent project deleted its folder.")
        let latest = try store.resolve()
        try require(latest?.lastPathComponent == urls[11].lastPathComponent, "Removal did not leave the expected latest project.")
        let initial = store.recentProjects()[0]
        let renamed = root.appendingPathComponent("Renamed Project")
        try files.moveItem(at: urls[11], to: renamed)
        let moved = store.recentProjects()[0]
        try require(moved.id == initial.id && moved.url?.lastPathComponent == renamed.lastPathComponent && moved.isAvailable,
                    "Renaming a project lost its identity or availability.")

        let trash = root.appendingPathComponent(".Trash")
        try files.createDirectory(at: trash, withIntermediateDirectories: false)
        let trashed = trash.appendingPathComponent(renamed.lastPathComponent)
        try files.moveItem(at: renamed, to: trashed)
        do {
            _ = try store.resolve()
            throw SQLiteFixtureFailure("A trashed last project was restored.")
        } catch ProjectError.inaccessibleProject { }
        let unavailable = ProjectBookmarkStore(defaults: defaults).recentProjects()
        try require(unavailable.count == 9 && unavailable[0].id == initial.id &&
                    unavailable[0].url?.lastPathComponent == renamed.lastPathComponent && !unavailable[0].isAvailable,
                    "Unavailable recent did not retain its identity and last known path.")
        try files.moveItem(at: trashed, to: renamed)
        try require(store.recentProjects()[0].isAvailable, "Restored recent remained unavailable.")
        try files.removeItem(at: renamed)
        let deleted = store.recentProjects()[0]
        try require(deleted.id == initial.id && !deleted.isAvailable, "Deleted recent disappeared.")
        store.removeRecentProject(id: deleted.id)
        try require(store.recentProjects().count == 8, "Unavailable recent could not be removed.")
    }

    private static func verifyWorkspaceInitialization() async throws {
        let files = FileManager.default
        let nonce = UUID().uuidString
        let scratch = files.temporaryDirectory.appendingPathComponent("JobPipeline-new-workspace-\(nonce)", isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: scratch) }

        let suite = "JobPipeline-WorkspaceFixture-\(nonce)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let bookmarks = ProjectBookmarkStore(defaults: defaults)
        let store = ProjectStore(bookmarks: bookmarks)
        let newRoot = scratch.appendingPathComponent("New", isDirectory: true)
        try store.createProject(at: newRoot, accessURL: scratch)
        guard case let .loaded(created) = store.state else { throw SQLiteFixtureFailure("New workspace was not opened by ProjectStore.") }
        try require(created.applications.isEmpty && created.events.isEmpty && created.inboxItems.isEmpty && created.careerContext == nil,
                    "New workspace contains unexpected data.")
        let configuration = try ProjectStorage.resolve(rootURL: newRoot)
        try require(configuration == .v1, "New workspace has the wrong storage marker.")
        let data = newRoot.appendingPathComponent("data", isDirectory: true)
        let createdFiles = try files.contentsOfDirectory(atPath: data.path)
        try require(Set(createdFiles) == [ProjectStorage.markerFileName, configuration.databaseFile],
                    "New workspace created unexpected files.")
        let databaseURL = data.appendingPathComponent(configuration.databaseFile)
        let readOnly = try ProjectDatabase.openExisting(url: databaseURL, writable: false)
        try readOnly.checkIntegrity()
        let migrator = DatabaseMigrations.makeMigrator()
        let scoreMigrationApplied = try await readOnly.queue.read { try migrator.hasCompletedMigrations($0) }
        try require(scoreMigrationApplied, "New workspace did not apply the full migration chain.")
        try store.requireScoreStorageForMCP()
        let reopened = try SQLiteProjectLoader().load(projectRootURL: newRoot, database: readOnly)
        try readOnly.close()
        try require(reopened == created && store.mcpProjectMetadata().projectID == ProjectIdentity.identifier(for: reopened.rootURL),
                    "Reopening changed the workspace snapshot or ID.")

        let markerURL = data.appendingPathComponent(ProjectStorage.markerFileName)
        let parkedMarker = scratch.appendingPathComponent("parked-marker")
        try files.moveItem(at: markerURL, to: parkedMarker)
        do {
            try store.requireScoreStorageForMCP()
            throw SQLiteFixtureFailure("MCP preflight accepted a workspace missing its marker.")
        } catch ProjectWriteError.writeFailed { }
        try require(store.writeAccess == .unavailable && store.inboxWriteAvailability == .unavailable &&
                    store.mcpProjectMetadata().projectStatus == "workspace_unavailable",
                    "Missing storage did not invalidate all write channels.")
        try files.moveItem(at: parkedMarker, to: markerURL)
        try require(store.inboxWriteAvailability == .unavailable, "Write checks reused the invalidated connection.")
        store.reload()
        try store.requireScoreStorageForMCP()

        let parkedDatabase = scratch.appendingPathComponent("parked.sqlite")
        try files.moveItem(at: databaseURL, to: parkedDatabase)
        try files.copyItem(at: parkedDatabase, to: databaseURL)
        do {
            try store.deleteInboxItem(id: "inbox_0001")
            throw SQLiteFixtureFailure("Inbox write accepted a replacement SQLite file at the same path.")
        } catch InboxWriteError.writeFailed { }
        store.reload()
        try require(store.writeAccess == .unavailable, "Reload silently switched to a replacement database.")
        try files.removeItem(at: databaseURL)
        try files.moveItem(at: parkedDatabase, to: databaseURL)
        store.reload()
        try store.requireScoreStorageForMCP()

        try files.setAttributes([.posixPermissions: 0o444], ofItemAtPath: databaseURL.path)
        try require(store.inboxWriteAvailability == .readOnly && store.mcpProjectMetadata().projectStatus == "open",
                    "A readable, unwritable database was incorrectly classified as unavailable.")
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path)

        store.setHasUnsavedApplicationChanges(true)
        let parkedRoot = scratch.appendingPathComponent("parked-workspace")
        try files.moveItem(at: newRoot, to: parkedRoot)
        for _ in 0..<20 where store.writeAccess != .unavailable {
            try await Task.sleep(for: .milliseconds(150))
        }
        try require(store.writeAccess == .unavailable && !store.closeProject(),
                    "Polling missed the move or invalidation dropped draft protection.")
        try files.moveItem(at: parkedRoot, to: newRoot)
        for _ in 0..<20 where store.writeAccess != .writable {
            try await Task.sleep(for: .milliseconds(150))
        }
        try require(store.writeAccess == .writable && !store.closeProject(),
                    "Polling failed to reconnect or dropped draft protection after recovery.")

        try require(!store.closeProject() && store.hasOpenProject, "Project closed without resolving an unsaved draft.")
        try require(store.closeProject(discardingChanges: true) && !store.hasOpenProject, "Confirmed close did not unload the project.")
        try require(store.writeAccess == .readOnly && store.mcpProjectMetadata().projectID == nil,
                    "Closing retained write access or exposed the project through MCP.")
        try require(store.recentProjects().first?.url?.lastPathComponent == newRoot.lastPathComponent &&
                    files.fileExists(atPath: databaseURL.path), "Closing changed recent projects or removed the SQLite database.")
        try require(!store.closeProject(), "Closing without an active project should do nothing.")
        store.openRecentProject(at: newRoot)
        try require(store.hasOpenProject && store.mcpProjectMetadata().projectID == ProjectIdentity.identifier(for: newRoot),
                    "The closed project could not be reopened from Recents.")

        let restored = ProjectStore(bookmarks: bookmarks)
        guard case let .loaded(restoredProject) = restored.state else { throw SQLiteFixtureFailure("The new workspace bookmark was not restorable.") }
        try require(ProjectIdentity.identifier(for: restoredProject.rootURL) == ProjectIdentity.identifier(for: created.rootURL),
                    "Restoring the bookmark changed project identity.")

        func requireRejected(_ candidate: URL) throws {
            do {
                try store.createProject(at: candidate)
            } catch {
                return
            }
            throw SQLiteFixtureFailure("Workspace creation should have rejected \(candidate.lastPathComponent).")
        }

        try requireRejected(newRoot)
        let unrelated = scratch.appendingPathComponent("Nonempty", isDirectory: true)
        try files.createDirectory(at: unrelated, withIntermediateDirectories: false)
        let existingFile = unrelated.appendingPathComponent(".keep")
        try Data("original".utf8).write(to: existingFile)
        try requireRejected(unrelated)
        let originalContents = try String(contentsOf: existingFile, encoding: .utf8)
        try require(originalContents == "original", "An existing user file was modified.")
        let alias = scratch.appendingPathComponent("Symlink", isDirectory: true)
        try files.createSymbolicLink(at: alias, withDestinationURL: unrelated)
        try requireRejected(alias)

        let readOnlyRoot = scratch.appendingPathComponent("ReadOnly", isDirectory: true)
        try files.createDirectory(at: readOnlyRoot, withIntermediateDirectories: false)
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyRoot.path)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyRoot.path) }
        try requireRejected(readOnlyRoot)
        let readOnlyFiles = try files.contentsOfDirectory(atPath: readOnlyRoot.path)
        try require(readOnlyFiles.isEmpty, "Permission failure left files behind.")

        let empty = scratch.appendingPathComponent("Empty", isDirectory: true)
        try files.createDirectory(at: empty, withIntermediateDirectories: false)
        let userFile = empty.appendingPathComponent("data/keep.txt")
        var injectedFailure = false
        do {
            try ProjectStorage.initialize(rootURL: empty) {
                try Data("user file".utf8).write(to: userFile)
                injectedFailure = true
                throw SQLiteFixtureFailure("Injected open failure.")
            }
        } catch is SQLiteFixtureFailure { }
        try require(injectedFailure && files.fileExists(atPath: empty.path), "Failure did not preserve the preexisting directory.")
        let remainingFiles = try files.contentsOfDirectory(atPath: empty.appendingPathComponent("data").path)
        try require(Set(remainingFiles) == ["keep.txt"],
                    "Failure cleanup removed user data or left SQLite files.")
        let bookmarkedProjectID = try bookmarks.resolve().map(ProjectIdentity.identifier(for:))
        try require(bookmarkedProjectID == ProjectIdentity.identifier(for: newRoot),
                    "A rejected creation changed the project bookmark.")

        let newFailure = scratch.appendingPathComponent("NewFailure", isDirectory: true)
        var reachedOpen = false
        do {
            try ProjectStorage.initialize(rootURL: newFailure) {
                reachedOpen = true
                throw SQLiteFixtureFailure("Injected open failure for a new directory.")
            }
        } catch is SQLiteFixtureFailure { }
        try require(reachedOpen && !files.fileExists(atPath: newFailure.path), "Failure did not clean up the newly created workspace.")

        let otherEmpty = scratch.appendingPathComponent("AnotherEmpty", isDirectory: true)
        try files.createDirectory(at: otherEmpty, withIntermediateDirectories: false)
        try store.createProject(at: otherEmpty)
        guard case let .loaded(emptyProject) = store.state else { throw SQLiteFixtureFailure("An empty existing folder could not be initialized.") }
        try require(emptyProject.applications.isEmpty && emptyProject.events.isEmpty && emptyProject.inboxItems.isEmpty && emptyProject.careerContext == nil,
                    "An empty folder did not load as a blank workspace.")
    }

    private static func verifyRawPostingExtensions(database: ProjectDatabase) throws {
        try database.queue.read { db in
            let applicationJSON = try String.fetchOne(db, sql: "SELECT p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id WHERE a.id = 'app_9001'")
            let inboxJSON = try String.fetchOne(db, sql: "SELECT p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id LIMIT 1")
            try require(applicationJSON?.contains("future_capture") == true, "Unknown Application Posting field was lost.")
            try require(inboxJSON?.contains("future_capture") == true, "Unknown Inbox Posting field was lost.")
        }
    }

    private static func verifyCareerContextInitializationGuards() throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("JobPipeline-CareerContext-guard-\(UUID().uuidString)", isDirectory: true)
        let expected = ProjectIdentity.identifier(for: rootURL)
        try ProjectStore.validateCareerContextInitialization(writable: true, expectedProjectID: expected, rootURL: rootURL)

        do {
            try ProjectStore.validateCareerContextInitialization(writable: false, expectedProjectID: expected, rootURL: rootURL)
            throw SQLiteFixtureFailure("Read-only SQLite project was accepted for Career Context initialization.")
        } catch ProjectWriteError.permissionDenied { }
        do {
            try ProjectStore.validateCareerContextInitialization(writable: true, expectedProjectID: "project_000000000000000000000000", rootURL: rootURL)
            throw SQLiteFixtureFailure("Mismatched project identity was accepted for Career Context initialization.")
        } catch ProjectWriteError.invalidData { }
    }

    private static func verifySQLiteStorageRouting(fixture: URL) throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("JobPipeline-SQLite-Phase3A-Fixture-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.copyItem(at: fixture, to: scratch)
        do {
            _ = try ProjectStorage.resolve(rootURL: scratch)
            throw SQLiteFixtureFailure("Unmarked JSONL project was accepted as runtime storage.")
        } catch ProjectError.storageConfiguration { }

        let databaseURL = scratch.appendingPathComponent("data/jobpipeline.sqlite")
        let imported = try JSONLProjectImporter().import(projectRootURL: scratch, databaseURL: databaseURL)
        try imported.close()
        let markerURL = scratch.appendingPathComponent("data/\(ProjectStorage.markerFileName)")
        try JSONEncoder().encode(SQLiteProjectStorageConfiguration.v1).write(to: markerURL, options: .atomic)
        try FileManager.default.removeItem(at: scratch.appendingPathComponent("data/applications.jsonl"))
        try FileManager.default.removeItem(at: scratch.appendingPathComponent("data/events.jsonl"))

        let configuration = try ProjectStorage.resolve(rootURL: scratch)
        let database = try ProjectDatabase(url: scratch.appendingPathComponent("data/\(configuration.databaseFile)"), createIfMissing: false)
        let project = try SQLiteProjectLoader().load(projectRootURL: scratch, database: database)
        try require(!project.applications.isEmpty && !project.events.isEmpty, "SQLite project failed to load after JSONL source files were removed.")
        try database.close()

        try FileManager.default.removeItem(at: databaseURL)
        do {
            _ = try ProjectStorage.resolve(rootURL: scratch)
            throw SQLiteFixtureFailure("Marked SQLite project without a database must not fall back to JSONL.")
        } catch ProjectError.storageConfiguration {
            // Expected.
        }
    }

    /// Explicit opt-in fixture generation for Phase 3A manual UI validation.
    /// It refuses to overwrite a directory and only imports the checked-in
    /// synthetic fixture; no user project or JSONL is ever migrated here.
    private static func createSQLiteProjectFixture(from fixture: URL, destination: URL) throws {
        guard !FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)) else {
            throw SQLiteFixtureFailure("Fixture destination already exists: \(destination.path)")
        }
        try FileManager.default.copyItem(at: fixture, to: destination)
        let databaseURL = destination.appendingPathComponent("data/jobpipeline.sqlite")
        let database = try JSONLProjectImporter().import(projectRootURL: destination, databaseURL: databaseURL)
        try database.close()
        let markerURL = destination.appendingPathComponent("data/\(ProjectStorage.markerFileName)")
        try JSONEncoder().encode(SQLiteProjectStorageConfiguration.v1).write(to: markerURL, options: .atomic)
        try FileManager.default.removeItem(at: destination.appendingPathComponent("data/applications.jsonl"))
        try FileManager.default.removeItem(at: destination.appendingPathComponent("data/events.jsonl"))
        _ = try ProjectStorage.resolve(rootURL: destination)
    }

    /// Explicit opt-in Phase 4A fixture. Unlike the older Phase 3 fixture it
    /// preserves the JSONL source and exercises the real migration sequence.
    private static func createMigratedSQLiteProjectFixture(from fixture: URL, destination: URL) throws {
        guard !FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)) else {
            throw SQLiteFixtureFailure("Fixture destination already exists: \(destination.path)")
        }
        try FileManager.default.copyItem(at: fixture, to: destination)
        let result = try JSONLToSQLiteMigrationService().migrate(projectRootURL: destination)
        try require(FileManager.default.fileExists(atPath: result.databaseURL.path), "Migrated fixture database was not created.")
        _ = try ProjectStorage.resolve(rootURL: destination)
        let loaded = try SQLiteProjectLoader().load(projectRootURL: destination, databaseURL: result.databaseURL)
        try require(!loaded.applications.isEmpty, "Migrated fixture could not be reopened from SQLite.")
    }

    private static func verifyJSONLToSQLiteMigration(fixture: URL) throws {
        let scratch = try copiedFixture(from: fixture, label: "migration-success")
        defer { try? FileManager.default.removeItem(at: scratch) }
        _ = try addUnknownPostingFields(to: scratch)
        let sourceBefore = try migrationSourceData(rootURL: scratch)

        let result = try JSONLToSQLiteMigrationService().migrate(projectRootURL: scratch)
        try require(FileManager.default.fileExists(atPath: result.databaseURL.path), "Successful migration did not move the SQLite database into data/.")
        let sourceAfter = try migrationSourceData(rootURL: scratch)
        try require(sourceAfter == sourceBefore, "Successful migration modified source JSONL or Schema data.")
        let manifestURL = result.backupURL.appendingPathComponent("manifest.json")
        let manifest = try JSONDecoder().decode(ProjectMigrationBackupManifest.self, from: Data(contentsOf: manifestURL))
        try require(manifest.sourceFiles == result.sourceFiles && !manifest.sourceFiles.isEmpty, "Migration backup manifest did not record source hashes.")
        _ = try ProjectStorage.resolve(rootURL: scratch)
        let source = try ProjectLoader().load(rootURL: scratch)
        let reopened = try SQLiteProjectLoader().load(projectRootURL: scratch, databaseURL: result.databaseURL)
        try assertEquivalent(source, reopened)

        do {
            _ = try JSONLToSQLiteMigrationService().migrate(projectRootURL: scratch)
            throw SQLiteFixtureFailure("A second migration must not overwrite an already marked SQLite project.")
        } catch ProjectMigrationError.existingStorageMarker {
            // Expected.
        }

        try verifyMigrationBackupFailure(fixture: fixture)
        try verifyMigrationSourceChangeFailure(fixture: fixture)
        try verifyMigrationImportFailures(fixture: fixture)
        try verifyMigrationTemporaryDatabaseFailure(fixture: fixture)
        try verifyMigrationMarkerFailure(fixture: fixture)
        try verifyMigrationResidualArtifacts(fixture: fixture)
    }

    private static func verifyMigrationBackupFailure(fixture: URL) throws {
        let scratch = try copiedFixture(from: fixture, label: "migration-backup-failure")
        defer { try? FileManager.default.removeItem(at: scratch) }
        var hooks = ProjectMigrationHooks()
        hooks.beforeBackup = { throw ProjectMigrationError.backupFailed("fixture backup failure") }
        do {
            _ = try JSONLToSQLiteMigrationService(hooks: hooks).migrate(projectRootURL: scratch)
            throw SQLiteFixtureFailure("Injected backup failure was accepted.")
        } catch ProjectMigrationError.backupFailed {
            // Expected.
        }
        try requireNoMigrationMarkerOrDatabase(rootURL: scratch, context: "backup failure")
    }

    private static func verifyMigrationSourceChangeFailure(fixture: URL) throws {
        let scratch = try copiedFixture(from: fixture, label: "migration-source-change")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let applicationsURL = scratch.appendingPathComponent("data/applications.jsonl")
        let original = try Data(contentsOf: applicationsURL)
        var hooks = ProjectMigrationHooks()
        hooks.afterBackup = {
            var changed = original
            changed.append(0x0A)
            try changed.write(to: applicationsURL, options: .atomic)
        }
        do {
            _ = try JSONLToSQLiteMigrationService(hooks: hooks).migrate(projectRootURL: scratch)
            throw SQLiteFixtureFailure("Source mutation during migration was not detected.")
        } catch ProjectMigrationError.sourceChanged {
            // Expected.
        }
        try require(!FileManager.default.fileExists(atPath: scratch.appendingPathComponent("data/storage.json").path), "Source-change failure committed storage.json.")
    }

    private static func verifyMigrationImportFailures(fixture: URL) throws {
        let malformed = try copiedFixture(from: fixture, label: "migration-malformed")
        defer { try? FileManager.default.removeItem(at: malformed) }
        let malformedApplications = malformed.appendingPathComponent("data/applications.jsonl")
        let malformedSource = try Data(contentsOf: malformedApplications)
        try (String(decoding: malformedSource, as: UTF8.self) + "{not json}\n").write(to: malformedApplications, atomically: true, encoding: .utf8)
        let malformedBefore = try migrationSourceData(rootURL: malformed)
        do {
            _ = try JSONLToSQLiteMigrationService().migrate(projectRootURL: malformed)
            throw SQLiteFixtureFailure("Malformed JSONL was migrated.")
        } catch ProjectError.jsonlDecoding { }
        let malformedAfter = try migrationSourceData(rootURL: malformed)
        try require(malformedAfter == malformedBefore, "Rejected migration rewrote the malformed source.")
        try requireNoMigrationMarkerOrDatabase(rootURL: malformed, context: "Malformed JSONL")

        let brokenRelationship = try copiedFixture(from: fixture, label: "migration-relationship")
        defer { try? FileManager.default.removeItem(at: brokenRelationship) }
        let eventsURL = brokenRelationship.appendingPathComponent("data/events.jsonl")
        var lines = try String(contentsOf: eventsURL, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
        var event = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as! [String: Any]
        event["application_id"] = "app_4040"
        lines[0] = String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
        try (lines.joined(separator: "\n") + "\n").write(to: eventsURL, atomically: true, encoding: .utf8)
        let brokenBefore = try migrationSourceData(rootURL: brokenRelationship)
        do {
            _ = try JSONLToSQLiteMigrationService().migrate(projectRootURL: brokenRelationship)
            throw SQLiteFixtureFailure("Invalid Event relationship was migrated.")
        } catch ProjectMigrationError.validationFailed(let message) {
            let expected = JSONLProjectImportError.invalidRelationship("Event \(event["id"] as! String) 无法关联到有效 Application")
            try require(message == expected.localizedDescription, "Migration did not report the invalid Event relationship.")
        }
        let brokenAfter = try migrationSourceData(rootURL: brokenRelationship)
        try require(brokenAfter == brokenBefore, "Rejected migration rewrote source data with a broken relationship.")
        try requireNoMigrationMarkerOrDatabase(rootURL: brokenRelationship, context: "Invalid Event relationship")
    }

    private static func verifyMigrationTemporaryDatabaseFailure(fixture: URL) throws {
        let scratch = try copiedFixture(from: fixture, label: "migration-corrupt-temp")
        defer { try? FileManager.default.removeItem(at: scratch) }
        var hooks = ProjectMigrationHooks()
        hooks.afterTemporaryDatabaseClosed = { databaseURL in
            try Data("not a sqlite database".utf8).write(to: databaseURL, options: .atomic)
        }
        do {
            _ = try JSONLToSQLiteMigrationService(hooks: hooks).migrate(projectRootURL: scratch)
            throw SQLiteFixtureFailure("Corrupted temporary SQLite database was committed.")
        } catch ProjectMigrationError.validationFailed {
            // Expected.
        }
        try require(!FileManager.default.fileExists(atPath: scratch.appendingPathComponent("data/storage.json").path), "Temporary-database failure committed storage.json.")
    }

    private static func verifyMigrationMarkerFailure(fixture: URL) throws {
        let scratch = try copiedFixture(from: fixture, label: "migration-marker-failure")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let sourceBefore = try migrationSourceData(rootURL: scratch)
        var hooks = ProjectMigrationHooks()
        hooks.beforeMarkerCommit = { throw ProjectMigrationError.markerCommitFailed("fixture marker failure") }
        do {
            _ = try JSONLToSQLiteMigrationService(hooks: hooks).migrate(projectRootURL: scratch)
            throw SQLiteFixtureFailure("Marker commit failure was accepted.")
        } catch ProjectMigrationError.markerCommitFailed {
            // Expected. The unmarked database remains for manual recovery.
        }
        let sourceAfter = try migrationSourceData(rootURL: scratch)
        try require(sourceAfter == sourceBefore, "Marker failure changed source JSONL.")
        try require(FileManager.default.fileExists(atPath: scratch.appendingPathComponent("data/jobpipeline.sqlite").path), "Marker failure unexpectedly removed the completed database.")
        try require(!FileManager.default.fileExists(atPath: scratch.appendingPathComponent("data/storage.json").path), "Marker failure committed storage.json.")
    }

    private static func verifyMigrationResidualArtifacts(fixture: URL) throws {
        let existingTarget = try copiedFixture(from: fixture, label: "migration-existing-target")
        defer { try? FileManager.default.removeItem(at: existingTarget) }
        let finalDatabase = existingTarget.appendingPathComponent("data/jobpipeline.sqlite")
        try Data().write(to: finalDatabase)
        do {
            _ = try JSONLToSQLiteMigrationService().migrate(projectRootURL: existingTarget)
            throw SQLiteFixtureFailure("Existing SQLite target was overwritten.")
        } catch ProjectMigrationError.existingSQLiteArtifacts {
            // Expected.
        }

        let residue = try copiedFixture(from: fixture, label: "migration-residue")
        defer { try? FileManager.default.removeItem(at: residue) }
        try Data().write(to: residue.appendingPathComponent("data/.jobpipeline-migration-residue.sqlite"))
        do {
            _ = try JSONLToSQLiteMigrationService().migrate(projectRootURL: residue)
            throw SQLiteFixtureFailure("Temporary migration residue was ignored.")
        } catch ProjectMigrationError.temporaryArtifacts {
            // Expected.
        }
    }

    private static func copiedFixture(from fixture: URL, label: String) throws -> URL {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("JobPipeline-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: fixture, to: destination)
        return destination
    }

    private static func migrationSourceData(rootURL: URL) throws -> [String: Data] {
        let paths = ["data/applications.jsonl", "data/events.jsonl", "schema/application.schema.json", "schema/event.schema.json", "data/inbox.jsonl", "schema/inbox.schema.json"]
        return try paths.reduce(into: [String: Data]()) { result, path in
            let url = rootURL.appendingPathComponent(path)
            if FileManager.default.fileExists(atPath: url.path) {
                result[path] = try Data(contentsOf: url)
            }
        }
    }

    private static func requireNoMigrationMarkerOrDatabase(rootURL: URL, context: String) throws {
        try require(!FileManager.default.fileExists(atPath: rootURL.appendingPathComponent("data/storage.json").path), "\(context) committed storage.json.")
        try require(!FileManager.default.fileExists(atPath: rootURL.appendingPathComponent("data/jobpipeline.sqlite").path), "\(context) promoted a SQLite database.")
    }

    private static func verifyRepositoryWrites(databaseURL: URL) throws {
        let database = try ProjectDatabase(url: databaseURL, createIfMissing: false)
        defer { try? database.close() }
        try database.queue.write { db in try ScoreMigrationV5.migrate(db) }
        let fixedNow = Date(timeIntervalSince1970: 1_795_795_200)
        let repository = SQLiteProjectRepository(database: database, now: { fixedNow })

        let original = try repository.application(id: "app_9001")
        let originalRevision = ApplicationRevision.value(for: original)
        let originalPostingJSON = try database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id WHERE a.id = 'app_9001'")
        }
        let assessmentUpdated = try repository.updateAssessment(
            applicationID: original.id,
            assessment: ApplicationAssessment(notes: "更新后的评估"),
            expectedRevision: originalRevision
        )
        try require(assessmentUpdated.assessment.notes == "更新后的评估", "Assessment update did not persist.")
        let postingAfterAssessment = try database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id WHERE a.id = 'app_9001'")
        }
        try require(postingAfterAssessment == originalPostingJSON, "Assessment update rewrote posting_json.")
        do {
            _ = try repository.updateAssessment(
                applicationID: original.id,
                assessment: ApplicationAssessment(notes: nil),
                expectedRevision: originalRevision
            )
            throw SQLiteFixtureFailure("Stale Application revision should reject update.")
        } catch SQLiteProjectRepositoryError.staleApplication {
            // Expected.
        }

        let trackingUpdated = try repository.updateTracking(
            applicationID: original.id,
            tracking: ApplicationTracking(
                status: "active", stage: "interview", priority: "high",
                appliedDate: original.tracking.appliedDate, lastUpdated: nil,
                nextFollowUp: "2026-11-24", contactText: "测试联系人", sourceText: "BOSS"
            ),
            expectedRevision: ApplicationRevision.value(for: assessmentUpdated)
        )
        try require(trackingUpdated.tracking.stage == "interview", "Tracking update did not persist.")
        let postingAfterTracking = try database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id WHERE a.id = 'app_9001'")
        }
        try require(postingAfterTracking == originalPostingJSON, "Tracking update rewrote posting_json.")

        let posting = makePosting(url: "https://www.zhipin.com/job_detail/sqlite-created")
        let rawPosting = try rawPostingJSON(posting, unknownKey: "repository_unknown")
        let creation = try repository.createApplication(SQLiteApplicationCreateRequest(
            postingOrigin: "boss_capture", posting: posting, rawPostingJSON: rawPosting,
            assessment: ApplicationAssessment(notes: "SQLite 创建"),
            tracking: ApplicationTracking(
                status: "applied", stage: nil, priority: "medium", appliedDate: "2026-11-20",
                lastUpdated: nil, nextFollowUp: nil, contactText: nil, sourceText: "fixture"
            ),
            event: ApplicationCreationEvent(date: "2026-11-20", type: "applied", detail: "事务创建", source: "fixture")
        ))
        try require(creation.created && creation.eventID != nil, "Application and Event were not created together.")
        let createdEvents = try repository.events(applicationID: creation.applicationID)
        try require(createdEvents.count == 1, "Created Event was not linked to Application.")
        let createdRaw = try database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id WHERE a.id = ?", arguments: [creation.applicationID])
        }
        try require(createdRaw?.contains("repository_unknown") == true, "Create lost unknown posting JSON fields.")

        let mcpUpdateSource = try repository.application(id: creation.applicationID)
        let mcpUpdate = try repository.update(request: ApplicationUpdateRequest(
            applicationID: creation.applicationID,
            operations: [
                ApplicationUpdateOperation(path: "posting.job.description", value: .string("MCP 更新后的原始 JD。")),
                ApplicationUpdateOperation(path: "assessment.notes", value: .string("MCP 更新评估")),
                ApplicationUpdateOperation(path: "tracking.priority", value: .string("high")),
            ],
            postingMode: "replace_provided",
            expectedRevision: ApplicationRevision.value(for: mcpUpdateSource),
            event: ApplicationCreationEvent(date: "2026-11-21", type: "note", detail: "MCP 更新", source: "fixture")
        ))
        try require(mcpUpdate.updated && mcpUpdate.eventID != nil && mcpUpdate.changedFields.count == 3, "MCP update did not atomically persist requested changes.")
        let mcpUpdatedApplication = try repository.application(id: creation.applicationID)
        try require(mcpUpdatedApplication.posting.job.description == "MCP 更新后的原始 JD。" && mcpUpdatedApplication.assessment.notes == "MCP 更新评估" && mcpUpdatedApplication.tracking.priority == "high", "MCP update returned inconsistent Application fields.")
        let rawAfterMCPUpdate = try database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id WHERE a.id = ?", arguments: [creation.applicationID])
        }
        try require(rawAfterMCPUpdate?.contains("repository_unknown") == true, "MCP Posting update lost unknown raw JSON fields.")
        do {
            _ = try repository.update(request: ApplicationUpdateRequest(
                applicationID: creation.applicationID,
                operations: [ApplicationUpdateOperation(path: "assessment.notes", value: .string("过期更新"))],
                postingMode: "fill_missing",
                expectedRevision: ApplicationRevision.value(for: mcpUpdateSource),
                event: nil
            ))
            throw SQLiteFixtureFailure("Stale MCP Application revision should reject update.")
        } catch SQLiteProjectRepositoryError.staleApplication {
            // Expected.
        }

        let editorDraftSource = mcpUpdatedApplication
        var editorDraft = ApplicationDraft(application: editorDraftSource)
        editorDraft.priority = "high"
        editorDraft.notes = "SQLite 原生编辑"
        let editorSaved = try repository.save(
            draft: editorDraft,
            deletingEventIDs: Set(creation.eventID.map { [$0] } ?? [])
        )
        try require(editorSaved.tracking.priority == "high" && editorSaved.assessment.notes == "SQLite 原生编辑", "SQLite editor save did not update assessment and tracking.")
        let editorEvents = try repository.events(applicationID: creation.applicationID)
        try require(editorEvents.count == 2 && editorEvents.contains(where: { $0.type == "note" }) && editorEvents.contains(where: { $0.type == "application_updated" }), "SQLite editor save did not atomically replace the deleted Event with an update Event.")
        let eventToDelete = editorEvents[0]
        let eventRequest = EventDeletionRequest(expectedProjectID: "project_fixture", applicationID: creation.applicationID, eventID: eventToDelete.id, expectedRevision: ApplicationRevision.value(for: editorSaved), expectedEventRevision: EventRevision.value(for: eventToDelete), idempotencyKey: "fixture-event-delete")
        let eventOutcome = try repository.deleteApplicationEvent(eventRequest)
        try require(!eventOutcome.idempotentReplay, "First Event deletion was marked as replay.")
        let replayedEvent = try repository.deleteApplicationEvent(eventRequest)
        try require(replayedEvent.idempotentReplay, "Event deletion retry did not replay.")
        let remainingEvents = try repository.events(applicationID: creation.applicationID)
        try require(remainingEvents.count == 1 && remainingEvents[0].id != eventToDelete.id, "Event deletion changed another Event.")
        let applicationAfterEventDeletion = try repository.application(id: creation.applicationID)
        try require(applicationAfterEventDeletion == editorSaved, "Event deletion modified Application data.")
        do {
            _ = try repository.deleteApplicationEvent(.init(expectedProjectID: eventRequest.expectedProjectID, applicationID: eventRequest.applicationID, eventID: remainingEvents[0].id, expectedRevision: eventRequest.expectedRevision, expectedEventRevision: EventRevision.value(for: remainingEvents[0]), idempotencyKey: eventRequest.idempotencyKey))
            throw SQLiteFixtureFailure("Different Event request reused an idempotency key.")
        } catch SQLiteProjectRepositoryError.invalidData { }
        do {
            _ = try repository.deleteApplicationEvent(.init(expectedProjectID: eventRequest.expectedProjectID, applicationID: eventRequest.applicationID, eventID: remainingEvents[0].id, expectedRevision: eventRequest.expectedRevision, expectedEventRevision: "stale", idempotencyKey: "fixture-event-stale"))
            throw SQLiteFixtureFailure("Stale Event revision was accepted.")
        } catch SQLiteProjectRepositoryError.invalidData { }
        do {
            _ = try repository.deleteApplicationEvent(.init(expectedProjectID: eventRequest.expectedProjectID, applicationID: eventRequest.applicationID, eventID: remainingEvents[0].id, expectedRevision: "stale", expectedEventRevision: EventRevision.value(for: remainingEvents[0]), idempotencyKey: "fixture-app-stale"))
            throw SQLiteFixtureFailure("Stale Application revision was accepted.")
        } catch SQLiteProjectRepositoryError.staleApplication { }
        do {
            _ = try repository.deleteApplicationEvent(.init(expectedProjectID: eventRequest.expectedProjectID, applicationID: eventRequest.applicationID, eventID: "evt_999999", expectedRevision: eventRequest.expectedRevision, expectedEventRevision: "missing", idempotencyKey: "fixture-event-missing"))
            throw SQLiteFixtureFailure("Missing Event was accepted.")
        } catch SQLiteProjectRepositoryError.eventNotFound { }
        let unrelated = try repository.createEvent(applicationID: "app_9001", date: "2026-11-21", type: "note", detail: nil, source: "fixture")
        do {
            _ = try repository.deleteApplicationEvent(.init(expectedProjectID: eventRequest.expectedProjectID, applicationID: eventRequest.applicationID, eventID: unrelated.id, expectedRevision: eventRequest.expectedRevision, expectedEventRevision: EventRevision.value(for: unrelated), idempotencyKey: "fixture-event-owner"))
            throw SQLiteFixtureFailure("Wrong Event owner was accepted.")
        } catch SQLiteProjectRepositoryError.invalidData { }
        try database.queue.write { db in
            try db.execute(sql: "CREATE TRIGGER fixture_fail_event_idempotency BEFORE INSERT ON event_deletion_requests BEGIN SELECT RAISE(ABORT, 'fixture event rollback'); END")
        }
        do {
            _ = try repository.deleteApplicationEvent(.init(expectedProjectID: eventRequest.expectedProjectID, applicationID: eventRequest.applicationID, eventID: remainingEvents[0].id, expectedRevision: eventRequest.expectedRevision, expectedEventRevision: EventRevision.value(for: remainingEvents[0]), idempotencyKey: "fixture-event-rollback"))
            throw SQLiteFixtureFailure("Injected Event deletion failure was accepted.")
        } catch is DatabaseError { }
        try database.queue.write { db in try db.execute(sql: "DROP TRIGGER fixture_fail_event_idempotency") }
        let afterRollback = try repository.events(applicationID: creation.applicationID)
        try require(afterRollback == remainingEvents, "Failed Event deletion did not roll back.")
        try repository.deleteEvent(id: unrelated.id)
        let rawAfterEditorSave = try database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id WHERE a.id = ?", arguments: [creation.applicationID])
        }
        try require(rawAfterEditorSave == rawAfterMCPUpdate, "SQLite editor save rewrote posting_json.")

        do {
            _ = try repository.createEvent(applicationID: creation.applicationID, date: "2026-11-21", type: "follow_up", detail: nil, source: "fixture", requestedID: "evt_9001")
            throw SQLiteFixtureFailure("Existing requested Event ID should reject creation.")
        } catch SQLiteProjectRepositoryError.duplicateID("evt_9001") {
            // Expected.
        }

        do {
            _ = try repository.createApplication(SQLiteApplicationCreateRequest(
                postingOrigin: "boss_capture", posting: makePosting(url: "https://www.zhipin.com/job_detail/id-conflict"),
                assessment: ApplicationAssessment(notes: nil),
                tracking: basicTracking(), requestedID: "app_9001"
            ))
            throw SQLiteFixtureFailure("Existing requested Application ID should reject creation.")
        } catch SQLiteProjectRepositoryError.duplicateID("app_9001") {
            // Expected.
        }

        let failedURL = "https://www.zhipin.com/job_detail/rollback"
        do {
            _ = try repository.createApplication(SQLiteApplicationCreateRequest(
                postingOrigin: "boss_capture", posting: makePosting(url: failedURL),
                assessment: ApplicationAssessment(notes: nil), tracking: basicTracking(),
                event: ApplicationCreationEvent(date: "not-a-date", type: "applied", detail: nil, source: "fixture")
            ))
            throw SQLiteFixtureFailure("Invalid Event should roll back Application creation.")
        } catch SQLiteProjectRepositoryError.invalidData {
            // Expected.
        }
        let failedCount = try database.queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM applications a JOIN job_postings p ON p.id = a.posting_id WHERE p.posting_json LIKE ?", arguments: ["%\(failedURL)%"])
        }
        try require(failedCount == 0, "Failed Application/Event creation left a partial Application.")

        do {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO events (id, application_id, date, type, detail, source) VALUES ('evt_9999', 'app_4040', '2026-11-20', 'applied', NULL, 'fixture')")
            }
            throw SQLiteFixtureFailure("SQLite foreign key should reject orphan Event.")
        } catch let error as DatabaseError {
            try require(error.description.localizedCaseInsensitiveContains("foreign key"), "Unexpected SQLite foreign-key error: \(error)")
        }

        if !editorEvents.isEmpty {
            for event in remainingEvents {
                try repository.deleteEvent(id: event.id)
            }
            let eventsAfterDeletion = try repository.events(applicationID: creation.applicationID)
            try require(eventsAfterDeletion.isEmpty, "Event deletion did not persist.")
        }

        let inboxPosting = makePosting(url: "https://www.zhipin.com/job_detail/sqlite-created")
        let inboxRaw = try rawPostingJSON(inboxPosting, unknownKey: "inbox_repository_unknown")
        let inboxCreation = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-20T03:46:32.123Z", collectionStatus: .collected,
            posting: inboxPosting, rawPostingJSON: inboxRaw
        ))
        try require(inboxCreation.created, "Inbox create did not persist.")
        let savedInbox = try repository.inboxItem(id: inboxCreation.inboxID)
        let inboxRevision = InboxRevision.value(for: savedInbox)
        let updatedInbox = try repository.updateInboxManagement(
            inboxID: savedInbox.id, collectionStatus: .reviewed, applicationID: creation.applicationID,
            expectedRevision: inboxRevision
        )
        try require(updatedInbox.collectionStatus == .reviewed && updatedInbox.applicationID == creation.applicationID, "Inbox management update did not persist.")
        do {
            _ = try repository.updateInboxManagement(
                inboxID: savedInbox.id, collectionStatus: .dismissed, applicationID: nil, expectedRevision: inboxRevision
            )
            throw SQLiteFixtureFailure("Stale Inbox revision should reject update.")
        } catch SQLiteProjectRepositoryError.staleInbox {
            // Expected.
        }
        let duplicateInbox = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-20T03:46:32.123Z", collectionStatus: .collected,
            posting: inboxPosting
        ))
        try require(!duplicateInbox.created && duplicateInbox.inboxID == savedInbox.id, "Inbox duplicate URL was not detected.")
        do {
            _ = try repository.createInbox(SQLiteInboxCreateRequest(
                captureSource: .safariDOM, capturedAt: "2026-11-20T03:46:32.123Z", collectionStatus: .collected,
                posting: makePosting(url: "https://www.zhipin.com/job_detail/inbox-id-conflict"), requestedID: "inbox_0001"
            ))
            throw SQLiteFixtureFailure("Existing requested Inbox ID should reject creation.")
        } catch SQLiteProjectRepositoryError.duplicateID("inbox_0001") {
            // Expected.
        }
        let inboxRawAfterUpdate = try database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id WHERE i.id = ?", arguments: [savedInbox.id])
        }
        try require(inboxRawAfterUpdate?.contains("inbox_repository_unknown") == true, "Inbox management update rewrote posting_json.")
        try repository.deleteInbox(id: savedInbox.id, expectedRevision: InboxRevision.value(for: updatedInbox))
        do {
            _ = try repository.inboxItem(id: savedInbox.id)
            throw SQLiteFixtureFailure("Inbox deletion did not persist.")
        } catch SQLiteProjectRepositoryError.inboxNotFound {
            // Expected.
        }

        try verifyInboxEnrichment(repository: repository, database: database, linkedApplicationID: creation.applicationID)
        try verifyBulkInboxDeletion(repository: repository, database: database, linkedApplicationID: creation.applicationID)

        let observingDatabase = try ProjectDatabase(url: databaseURL, createIfMissing: false)
        defer { try? observingDatabase.close() }
        let dataVersionBeforeExternalCommit = try observingDatabase.dataVersion()
        _ = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-20T03:46:33.123Z", collectionStatus: .collected,
            posting: makePosting(url: "https://www.zhipin.com/job_detail/data-version-observer")
        ))
        let dataVersionAfterExternalCommit = try observingDatabase.dataVersion()
        try require(dataVersionAfterExternalCommit != dataVersionBeforeExternalCommit, "SQLite data_version did not observe a commit from another connection.")

        let conversion = try verifyInboxConversion(repository: repository, database: database)
        try verifyConcurrentInboxConversion(repository: repository)
        try verifyConcurrentApplicationAllocation(repository: repository)
        try database.checkIntegrity()

        try database.close()
        let reopened = try ProjectDatabase(url: databaseURL, createIfMissing: false)
        defer { try? reopened.close() }
        let reopenedRepository = SQLiteProjectRepository(database: reopened, now: { fixedNow })
        _ = try reopenedRepository.application(id: creation.applicationID)
        let reopenedEvents = try reopenedRepository.events(applicationID: creation.applicationID)
        try require(reopenedEvents.isEmpty, "Deleted Event reappeared after reopen.")
        let afterRestart = try reopenedRepository.convertInboxToApplication(conversion.request)
        try require(afterRestart.status == .alreadyConverted && afterRestart.applicationID == conversion.outcome.applicationID, "Conversion was not idempotent after database reopen.")
    }

    private static func verifyInboxEnrichment(repository: SQLiteProjectRepository, database: ProjectDatabase, linkedApplicationID: String) throws {
        let base = makePosting(url: "https://www.zhipin.com/job_detail/enrichment-fixture")
        func posting(company: String?, salary: String?, truncated: Bool = false) throws -> ApplicationPosting {
            var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as! [String: Any]
            var companyObject = object["company"] as! [String: Any]
            companyObject["name"] = company ?? NSNull()
            object["company"] = companyObject
            var job = object["job"] as! [String: Any]
            job["salary_text"] = salary ?? NSNull()
            object["job"] = job
            var metadata = object["metadata"] as! [String: Any]
            metadata["status"] = "partial"
            metadata["missing_fields"] = ["company.name", "job.salary_text"]
            metadata["errors"] = truncated ? ["desktop_company_name_truncated", "other_warning"] : ["other_warning"]
            object["metadata"] = metadata
            return try JSONDecoder().decode(ApplicationPosting.self, from: JSONSerialization.data(withJSONObject: object))
        }
        let old = try posting(company: "示例...", salary: nil, truncated: true)
        let matchingApplication = try repository.createApplication(SQLiteApplicationCreateRequest(
            postingOrigin: "boss_capture", posting: old,
            assessment: ApplicationAssessment(notes: "fixture"),
            tracking: ApplicationTracking(status: "applied", stage: nil, priority: "medium", appliedDate: "2026-11-20", lastUpdated: nil, nextFollowUp: nil, contactText: nil, sourceText: "fixture"),
            event: ApplicationCreationEvent(date: "2026-11-20", type: "applied", detail: "fixture", source: "fixture")
        ))
        let linkedApplicationID = matchingApplication.applicationID
        let raw = try rawPostingJSON(old, unknownKey: "future_enrichment")
        let created = try repository.createInbox(.init(captureSource: .safariDOM, capturedAt: "2026-11-20T03:46:32.123Z", collectionStatus: .dismissed, applicationID: linkedApplicationID, posting: old, rawPostingJSON: raw))
        let before = try repository.inboxItem(id: created.inboxID)
        let incoming = try posting(company: "示例科技有限公司", salary: "10-20K")
        let outcome = try repository.createInbox(.init(captureSource: .safariDOM, capturedAt: "2026-11-21T03:46:32.123Z", collectionStatus: .collected, posting: incoming))
        try require(!outcome.created && outcome.didMutate && outcome.enrichedFields.contains("company.name") && outcome.enrichedFields.contains("job.salary_text"), "Expected missing and truncated fields to be enriched.")
        let after = try repository.inboxItem(id: created.inboxID)
        try require(after.collectionStatus == .dismissed && after.applicationID == linkedApplicationID && after.capturedAt == before.capturedAt, "Enrichment changed Inbox management fields.")
        try require(after.posting.company.name == "示例科技有限公司" && after.posting.job.salaryText == "10-20K", "Enrichment did not preserve field values.")
        try require(after.posting.metadata.status == "success" && after.posting.metadata.errors == ["other_warning"], "Enrichment metadata was not recalculated.")
        let persisted = try database.queue.read { db in try String.fetchOne(db, sql: "SELECT p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id WHERE i.id = ?", arguments: [created.inboxID]) }
        try require(persisted?.contains("future_enrichment") == true && InboxRevision.value(for: before) != InboxRevision.value(for: after), "Enrichment lost unknown fields or revision did not change.")
        let retry = try repository.createInbox(.init(captureSource: .safariDOM, capturedAt: "2026-11-21T03:46:32.123Z", collectionStatus: .collected, posting: incoming))
        try require(!retry.didMutate, "Identical enrichment retry mutated data.")
        let retryRaw = try database.queue.read { db in try String.fetchOne(db, sql: "SELECT p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id WHERE i.id = ?", arguments: [created.inboxID]) }
        try require(retryRaw == persisted, "No-op retry rewrote raw posting JSON.")
        let conflict = try posting(company: "其他企业有限公司", salary: "99-100K")
        let conflictOutcome = try repository.createInbox(.init(captureSource: .safariDOM, capturedAt: "2026-11-21T03:46:32.123Z", collectionStatus: .collected, posting: conflict))
        try require(conflictOutcome.enrichedFields == ["company.name"] && conflictOutcome.conflictingFields == ["job.salary_text"], "Only company.name should take the latest value.")
        let latest = try repository.inboxItem(id: created.inboxID)
        try require(latest.posting.company.name == "其他企业有限公司" && latest.posting.job.salaryText == "10-20K", "Latest company name or existing salary was not preserved.")
        let conflictRaw = try database.queue.read { db in try String.fetchOne(db, sql: "SELECT p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id WHERE i.id = ?", arguments: [created.inboxID]) }
        try require(conflictRaw?.contains("future_enrichment") == true, "Company replacement lost unknown posting fields.")
        do {
            _ = try repository.updateInboxManagement(inboxID: before.id, collectionStatus: .reviewed, applicationID: linkedApplicationID, expectedRevision: InboxRevision.value(for: before))
            throw SQLiteFixtureFailure("Pre-enrichment revision was accepted.")
        } catch SQLiteProjectRepositoryError.staleInbox { }

        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO inbox_items (id, schema_version, capture_source, captured_at, collection_status, application_id, posting_id) SELECT 'inbox_888888', schema_version, capture_source, captured_at, collection_status, application_id, posting_id FROM inbox_items WHERE id = ?", arguments: [before.id])
        }
        let ambiguous = try repository.createInbox(.init(captureSource: .safariDOM, capturedAt: "2026-11-21T03:46:32.123Z", collectionStatus: .collected, posting: incoming))
        try require(!ambiguous.didMutate && ambiguous.conflictingFields.contains("identity.ambiguous"), "Multiple exact matches did not reject enrichment.")
        let afterAmbiguous = try database.queue.read { db in try String.fetchOne(db, sql: "SELECT p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id WHERE i.id = ?", arguments: [before.id]) }
        try require(afterAmbiguous == conflictRaw, "Ambiguous enrichment modified existing data.")
        try database.queue.write { db in try db.execute(sql: "DELETE FROM inbox_items WHERE id = 'inbox_888888'") }

        let rollbackPosting = try posting(company: nil, salary: nil)
        var rollbackObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rollbackPosting)) as! [String: Any]
        var rollbackMetadata = rollbackObject["metadata"] as! [String: Any]
        rollbackMetadata["source_url"] = "https://www.zhipin.com/job_detail/enrichment-rollback"
        rollbackObject["metadata"] = rollbackMetadata
        let rollbackOriginal = try JSONDecoder().decode(ApplicationPosting.self, from: JSONSerialization.data(withJSONObject: rollbackObject))
        let rollbackItem = try repository.createInbox(.init(captureSource: .safariDOM, capturedAt: "2026-11-20T03:46:32.123Z", collectionStatus: .collected, posting: rollbackOriginal))
        var incomingObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(incoming)) as! [String: Any]
        incomingObject["metadata"] = rollbackMetadata
        let rollbackIncoming = try JSONDecoder().decode(ApplicationPosting.self, from: JSONSerialization.data(withJSONObject: incomingObject))
        let rawBeforeFailure = try database.queue.read { db in try String.fetchOne(db, sql: "SELECT p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id WHERE i.id = ?", arguments: [rollbackItem.inboxID]) }
        try database.queue.write { db in
            try db.execute(sql: "CREATE TRIGGER fixture_fail_inbox_enrichment BEFORE UPDATE OF posting_json ON job_postings BEGIN SELECT RAISE(ABORT, 'fixture enrichment failure'); END")
        }
        do {
            _ = try repository.createInbox(.init(captureSource: .safariDOM, capturedAt: "2026-11-21T03:46:32.123Z", collectionStatus: .collected, posting: rollbackIncoming))
            throw SQLiteFixtureFailure("Injected enrichment failure was accepted.")
        } catch is DatabaseError { }
        try database.queue.write { db in try db.execute(sql: "DROP TRIGGER fixture_fail_inbox_enrichment") }
        let rawAfterFailure = try database.queue.read { db in try String.fetchOne(db, sql: "SELECT p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id WHERE i.id = ?", arguments: [rollbackItem.inboxID]) }
        try require(rawAfterFailure == rawBeforeFailure, "Failed enrichment changed raw posting.")
    }

    private static func verifyBulkInboxDeletion(
        repository: SQLiteProjectRepository,
        database: ProjectDatabase,
        linkedApplicationID: String
    ) throws {
        let first = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-22T01:02:03.456Z", collectionStatus: .collected,
            posting: makePosting(url: "https://www.zhipin.com/job_detail/bulk-delete-1")
        ))
        let second = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .iPhoneOCR, capturedAt: "2026-11-22T01:02:04.456Z", collectionStatus: .dismissed,
            posting: makePosting(url: "https://www.zhipin.com/job_detail/bulk-delete-2")
        ))
        let firstItem = try repository.inboxItem(id: first.inboxID)
        let secondItem = try repository.inboxItem(id: second.inboxID)
        let originalPosting = try database.queue.read { db in try String.fetchOne(db, sql: "SELECT p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id WHERE i.id = ?", arguments: [firstItem.id]) }
        let updated = try repository.updateInboxStatuses([
            .init(inboxID: firstItem.id, expectedRevision: try requiredInboxRevision(firstItem), collectionStatus: .dismissed),
            .init(inboxID: secondItem.id, expectedRevision: try requiredInboxRevision(secondItem), collectionStatus: .collected),
        ])
        try require(updated.updatedCount == 2 && updated.unchangedCount == 0, "Bulk status update failed.")
        let replay = try repository.updateInboxStatuses(updated.items.map { .init(inboxID: $0.inboxID, expectedRevision: $0.revision, collectionStatus: $0.inboxID == firstItem.id ? .dismissed : .collected) })
        try require(replay.updatedCount == 0 && replay.unchangedCount == 2, "Unchanged status was not a no-op.")
        let currentFirst = try repository.inboxItem(id: firstItem.id)
        let currentSecond = try repository.inboxItem(id: secondItem.id)
        let updatedPosting = try database.queue.read { db in try String.fetchOne(db, sql: "SELECT p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id WHERE i.id = ?", arguments: [firstItem.id]) }
        try require(updatedPosting == originalPosting, "Status update modified posting JSON.")
        do {
            _ = try repository.updateInboxStatuses([
                .init(inboxID: currentFirst.id, expectedRevision: try requiredInboxRevision(currentFirst), collectionStatus: .collected),
                .init(inboxID: currentSecond.id, expectedRevision: "stale", collectionStatus: .dismissed),
            ])
            throw SQLiteFixtureFailure("Stale status update was accepted.")
        } catch SQLiteProjectRepositoryError.staleInbox { }
        let afterConflict = try repository.inboxItem(id: currentFirst.id)
        try require(afterConflict.collectionStatus == .dismissed, "Stale batch changed another Inbox item.")
        let deleted = try repository.deleteInboxItems([
            .init(inboxID: currentFirst.id, expectedRevision: try requiredInboxRevision(currentFirst)),
            .init(inboxID: currentSecond.id, expectedRevision: try requiredInboxRevision(currentSecond)),
        ])
        try require(deleted.deletedCount == 2 && deleted.deletedInboxIDs == [firstItem.id, secondItem.id], "Bulk Inbox deletion returned an incorrect outcome.")
        for item in [firstItem, secondItem] {
            do {
                _ = try repository.inboxItem(id: item.id)
                throw SQLiteFixtureFailure("Bulk Inbox deletion left a requested record behind.")
            } catch SQLiteProjectRepositoryError.inboxNotFound {
                // Expected.
            }
        }

        let stale = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-22T01:02:05.456Z", collectionStatus: .collected,
            posting: makePosting(url: "https://www.zhipin.com/job_detail/bulk-delete-stale")
        ))
        let staleItem = try repository.inboxItem(id: stale.inboxID)
        let staleRevision = try requiredInboxRevision(staleItem)
        _ = try repository.updateInboxManagement(inboxID: staleItem.id, collectionStatus: .reviewed, applicationID: nil, expectedRevision: staleRevision)
        do {
            _ = try repository.deleteInboxItems([.init(inboxID: staleItem.id, expectedRevision: staleRevision)])
            throw SQLiteFixtureFailure("Stale Inbox revision was accepted for bulk deletion.")
        } catch SQLiteProjectRepositoryError.staleInbox {
            // Expected.
        }
        _ = try repository.inboxItem(id: staleItem.id)

        let linked = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-22T01:02:06.456Z", collectionStatus: .collected,
            applicationID: linkedApplicationID,
            posting: makePosting(url: "https://www.zhipin.com/job_detail/bulk-delete-linked")
        ))
        let linkedItem = try repository.inboxItem(id: linked.inboxID)
        do {
            _ = try repository.updateInboxStatuses([.init(inboxID: linkedItem.id, expectedRevision: try requiredInboxRevision(linkedItem), collectionStatus: .dismissed)])
            throw SQLiteFixtureFailure("Linked Inbox status update was accepted.")
        } catch SQLiteProjectRepositoryError.invalidData { }
        do {
            _ = try repository.deleteInboxItems([.init(inboxID: linkedItem.id, expectedRevision: try requiredInboxRevision(linkedItem))])
            throw SQLiteFixtureFailure("Application-linked Inbox was accepted for bulk deletion.")
        } catch SQLiteProjectRepositoryError.invalidData {
            // Expected.
        }
        let linkedAfterRejectedDeletion = try repository.inboxItem(id: linkedItem.id)
        try require(linkedAfterRejectedDeletion.applicationID == linkedApplicationID, "Bulk deletion modified an Application-linked Inbox.")

        let rollbackFirst = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-22T01:02:07.456Z", collectionStatus: .collected,
            posting: makePosting(url: "https://www.zhipin.com/job_detail/bulk-delete-rollback-1")
        ))
        let rollbackSecond = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-22T01:02:08.456Z", collectionStatus: .collected,
            posting: makePosting(url: "https://www.zhipin.com/job_detail/bulk-delete-rollback-2")
        ))
        let rollbackFirstItem = try repository.inboxItem(id: rollbackFirst.inboxID)
        let rollbackSecondItem = try repository.inboxItem(id: rollbackSecond.inboxID)
        try database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fixture_fail_bulk_inbox_delete BEFORE DELETE ON inbox_items
                WHEN OLD.id = '\(rollbackSecondItem.id)'
                BEGIN SELECT RAISE(ABORT, 'fixture bulk Inbox deletion failure'); END
                """)
        }
        defer {
            try? database.queue.write { db in
                try db.execute(sql: "DROP TRIGGER IF EXISTS fixture_fail_bulk_inbox_delete")
            }
        }
        do {
            _ = try repository.deleteInboxItems([
                .init(inboxID: rollbackFirstItem.id, expectedRevision: try requiredInboxRevision(rollbackFirstItem)),
                .init(inboxID: rollbackSecondItem.id, expectedRevision: try requiredInboxRevision(rollbackSecondItem)),
            ])
            throw SQLiteFixtureFailure("Injected bulk Inbox deletion failure was accepted.")
        } catch let error as DatabaseError {
            try require(error.description.contains("fixture bulk Inbox deletion failure"), "Unexpected bulk deletion rollback error: \(error)")
        }
        _ = try repository.inboxItem(id: rollbackFirstItem.id)
        _ = try repository.inboxItem(id: rollbackSecondItem.id)

        do {
            try ProjectStore.validateExpectedProjectID("project_000000000000000000000000", rootURL: FileManager.default.temporaryDirectory)
            throw SQLiteFixtureFailure("Mismatched expected_project_id was accepted.")
        } catch ProjectWriteError.invalidData {
            // Expected.
        }
    }

    private static func verifyInboxConversion(repository: SQLiteProjectRepository, database: ProjectDatabase) throws -> (request: SQLiteInboxConversionRequest, outcome: SQLiteInboxConversionOutcome) {
        let posting = makePosting(url: "https://www.zhipin.com/job_detail/convert-unknown")
        let rawPosting = try rawPostingJSON(posting, unknownKey: "conversion_unknown")
        let inbox = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-21T01:02:03.456Z", collectionStatus: .collected,
            posting: posting, rawPostingJSON: rawPosting
        ))
        let sourceInbox = try repository.inboxItem(id: inbox.inboxID)
        let request = SQLiteInboxConversionRequest(
            inboxID: sourceInbox.id,
            expectedInboxRevision: try requiredInboxRevision(sourceInbox),
            assessment: ApplicationAssessment(notes: "已实际投递"),
            tracking: ApplicationTracking(
                status: "applied", stage: "applied", priority: "high", appliedDate: "2026-11-21",
                lastUpdated: nil, nextFollowUp: nil, contactText: nil, sourceText: "BOSS"
            ),
            event: ApplicationCreationEvent(date: "2026-11-21", type: "applied", detail: "真实投递", source: "user")
        )
        let outcome = try repository.convertInboxToApplication(request)
        try require(outcome.status == .created && outcome.eventID != nil, "Inbox conversion did not create Application and Event.")
        let encodedOutcome = String(decoding: try JSONEncoder().encode(outcome), as: UTF8.self)
        try require(encodedOutcome.contains("\"inbox_id\"") && encodedOutcome.contains("\"application_id\"") && encodedOutcome.contains("\"event_id\""), "MCP conversion outcome did not use its documented snake_case fields.")
        guard let convertedApplicationID = outcome.applicationID else {
            throw SQLiteFixtureFailure("Created conversion did not return an Application ID.")
        }
        let convertedApplication = try repository.application(id: convertedApplicationID)
        try require(convertedApplication.postingOrigin == "boss_capture", "Safari Inbox conversion used the wrong posting_origin.")
        let linkedInbox = try repository.inboxItem(id: sourceInbox.id)
        try require(linkedInbox.applicationID == convertedApplicationID, "Inbox was not linked to converted Application.")
        let convertedEvents = try repository.events(applicationID: convertedApplicationID)
        try require(convertedEvents.count == 1 && convertedEvents[0].type == "applied" && convertedEvents[0].date == "2026-11-21", "Converted applied Event is invalid.")
        let rawApplication = try database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id WHERE a.id = ?", arguments: [convertedApplicationID])
        }
        try require(rawApplication?.contains("conversion_unknown") == true, "Conversion re-encoded and lost unknown Posting JSON fields.")
        let retry = try repository.convertInboxToApplication(request)
        try require(retry.status == .alreadyConverted && retry.applicationID == convertedApplicationID, "Repeated conversion created another Application.")

        do {
            _ = try repository.convertInboxToApplication(SQLiteInboxConversionRequest(
                inboxID: sourceInbox.id, expectedInboxRevision: "obsolete-revision",
                assessment: ApplicationAssessment(notes: "冲突重试"), tracking: appliedTracking(),
                event: ApplicationCreationEvent(date: "2026-11-21", type: "applied", detail: nil, source: "user")
            ))
            throw SQLiteFixtureFailure("Conflicting retry must not be accepted as already converted.")
        } catch SQLiteProjectRepositoryError.conversionConflict {
            // Expected: durable idempotency never overwrites the first conversion.
        }

        try verifyInvalidConversionInput(repository: repository)

        let stalePosting = makePosting(url: "https://www.zhipin.com/job_detail/convert-stale")
        let staleInboxOutcome = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-21T01:02:03.456Z", collectionStatus: .collected, posting: stalePosting
        ))
        let staleInbox = try repository.inboxItem(id: staleInboxOutcome.inboxID)
        let staleRevision = try requiredInboxRevision(staleInbox)
        let managed = try repository.updateInboxManagement(inboxID: staleInbox.id, collectionStatus: .reviewed, applicationID: nil, expectedRevision: staleRevision)
        do {
            _ = try repository.convertInboxToApplication(makeConversionRequest(inboxID: staleInbox.id, revision: staleRevision))
            throw SQLiteFixtureFailure("Stale Inbox conversion revision should reject conversion.")
        } catch SQLiteProjectRepositoryError.staleInbox {
            // Expected.
        }
        try require(managed.applicationID == nil, "Stale conversion unexpectedly linked Inbox.")

        let eventFailureURL = "https://www.zhipin.com/job_detail/convert-event-failure"
        let eventFailureInbox = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-21T01:02:03.456Z", collectionStatus: .collected,
            posting: makePosting(url: eventFailureURL)
        ))
        let eventFailureItem = try repository.inboxItem(id: eventFailureInbox.inboxID)
        try database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fixture_fail_conversion_event BEFORE INSERT ON events
                WHEN NEW.source = 'fixture-event-fail'
                BEGIN SELECT RAISE(ABORT, 'fixture event failure'); END
                """)
        }
        defer {
            try? database.queue.write { db in
                try db.execute(sql: "DROP TRIGGER IF EXISTS fixture_fail_conversion_event")
            }
        }
        do {
            _ = try repository.convertInboxToApplication(SQLiteInboxConversionRequest(
                inboxID: eventFailureItem.id, expectedInboxRevision: try requiredInboxRevision(eventFailureItem),
                assessment: ApplicationAssessment(notes: nil), tracking: appliedTracking(),
                event: ApplicationCreationEvent(date: "2026-11-21", type: "applied", detail: nil, source: "fixture-event-fail")
            ))
            throw SQLiteFixtureFailure("Event insert failure should roll back conversion.")
        } catch let error as DatabaseError {
            try require(error.description.contains("fixture event failure"), "Unexpected Event rollback error: \(error)")
        }
        let applicationsAfterEventFailure = try applicationCount(containing: eventFailureURL, database: database)
        let inboxAfterEventFailure = try repository.inboxItem(id: eventFailureItem.id)
        try require(applicationsAfterEventFailure == 0, "Event validation failure left a partial Application.")
        try require(inboxAfterEventFailure.applicationID == nil, "Event validation failure linked Inbox.")

        let linkFailureURL = "https://www.zhipin.com/job_detail/convert-link-failure"
        let linkFailureInbox = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-21T01:02:03.456Z", collectionStatus: .collected,
            posting: makePosting(url: linkFailureURL)
        ))
        let linkFailureItem = try repository.inboxItem(id: linkFailureInbox.inboxID)
        try database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fixture_fail_inbox_link BEFORE UPDATE OF application_id ON inbox_items
                WHEN NEW.id = '\(linkFailureItem.id)'
                BEGIN SELECT RAISE(ABORT, 'fixture inbox link failure'); END
                """)
        }
        defer {
            try? database.queue.write { db in
                try db.execute(sql: "DROP TRIGGER IF EXISTS fixture_fail_inbox_link")
            }
        }
        let eventsBeforeLinkFailure = try database.queue.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM events") }
        do {
            _ = try repository.convertInboxToApplication(makeConversionRequest(inboxID: linkFailureItem.id, revision: try requiredInboxRevision(linkFailureItem)))
            throw SQLiteFixtureFailure("Inbox link failure should roll back conversion.")
        } catch let error as DatabaseError {
            try require(error.description.contains("fixture inbox link failure"), "Unexpected Inbox-link rollback error: \(error)")
        }
        let applicationsAfterLinkFailure = try applicationCount(containing: linkFailureURL, database: database)
        let inboxAfterLinkFailure = try repository.inboxItem(id: linkFailureItem.id)
        let eventsAfterLinkFailure = try database.queue.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM events") }
        try require(applicationsAfterLinkFailure == 0, "Inbox link failure left a partial Application.")
        try require(eventsAfterLinkFailure == eventsBeforeLinkFailure, "Inbox link failure left a partial Event.")
        try require(inboxAfterLinkFailure.applicationID == nil, "Inbox link failure left an Inbox association.")

        let duplicateURL = "https://www.zhipin.com/job_detail/exact-duplicate"
        let duplicatePosting = makePosting(url: duplicateURL)
        _ = try repository.createApplication(SQLiteApplicationCreateRequest(
            postingOrigin: "boss_capture", posting: duplicatePosting, assessment: ApplicationAssessment(notes: nil), tracking: basicTracking()
        ))
        let duplicateInbox = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-21T01:02:03.456Z", collectionStatus: .collected, posting: duplicatePosting
        ))
        let duplicateItem = try repository.inboxItem(id: duplicateInbox.inboxID)
        let duplicateResult = try repository.convertInboxToApplication(makeConversionRequest(inboxID: duplicateItem.id, revision: try requiredInboxRevision(duplicateItem)))
        try require(duplicateResult.status == .possibleDuplicate && duplicateResult.applicationID == nil && duplicateResult.possibleDuplicateApplicationID != nil, "Exact Application URL duplicate should return possible_duplicate without linking.")
        let inboxAfterDuplicate = try repository.inboxItem(id: duplicateItem.id)
        try require(inboxAfterDuplicate.applicationID == nil, "Exact URL duplicate was incorrectly linked to another Application.")

        return (request, outcome)
    }

    private static func verifyInvalidConversionInput(repository: SQLiteProjectRepository) throws {
        let cases: [(String, ApplicationTracking, ApplicationCreationEvent)] = [
            ("tracking-not-applied", ApplicationTracking(status: "active", stage: nil, priority: "medium", appliedDate: "2026-11-21", lastUpdated: nil, nextFollowUp: nil, contactText: nil, sourceText: "fixture"), ApplicationCreationEvent(date: "2026-11-21", type: "applied", detail: nil, source: "user")),
            ("missing-applied-date", ApplicationTracking(status: "applied", stage: nil, priority: "medium", appliedDate: nil, lastUpdated: nil, nextFollowUp: nil, contactText: nil, sourceText: "fixture"), ApplicationCreationEvent(date: "2026-11-21", type: "applied", detail: nil, source: "user")),
            ("invalid-applied-date", ApplicationTracking(status: "applied", stage: nil, priority: "medium", appliedDate: "tomorrow", lastUpdated: nil, nextFollowUp: nil, contactText: nil, sourceText: "fixture"), ApplicationCreationEvent(date: "tomorrow", type: "applied", detail: nil, source: "user")),
            ("event-not-applied", appliedTracking(), ApplicationCreationEvent(date: "2026-11-21", type: "interview", detail: nil, source: "user")),
            ("event-date-mismatch", appliedTracking(), ApplicationCreationEvent(date: "2026-11-22", type: "applied", detail: nil, source: "user")),
        ]
        for (suffix, tracking, event) in cases {
            let inbox = try repository.createInbox(SQLiteInboxCreateRequest(
                captureSource: .safariDOM, capturedAt: "2026-11-21T01:02:03.456Z", collectionStatus: .collected,
                posting: makePosting(url: "https://www.zhipin.com/job_detail/convert-invalid-\(suffix)")
            ))
            let item = try repository.inboxItem(id: inbox.inboxID)
            do {
                _ = try repository.convertInboxToApplication(SQLiteInboxConversionRequest(
                    inboxID: item.id, expectedInboxRevision: try requiredInboxRevision(item),
                    assessment: ApplicationAssessment(notes: nil), tracking: tracking, event: event
                ))
                throw SQLiteFixtureFailure("Invalid conversion input \(suffix) was accepted.")
            } catch SQLiteProjectRepositoryError.invalidData {
                // Expected.
            }
            let persistedItem = try repository.inboxItem(id: item.id)
            try require(persistedItem.applicationID == nil, "Invalid conversion input \(suffix) linked Inbox.")
        }
    }

    private static func verifyConcurrentInboxConversion(repository: SQLiteProjectRepository) throws {
        let inbox = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-22T01:02:03.456Z", collectionStatus: .collected,
            posting: makePosting(url: "https://www.zhipin.com/job_detail/convert-concurrent")
        ))
        let item = try repository.inboxItem(id: inbox.inboxID)
        let request = try makeConversionRequest(inboxID: item.id, revision: requiredInboxRevision(item))
        let lock = NSLock()
        var outcomes: [SQLiteInboxConversionOutcome] = []
        var failures: [Error] = []
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            do {
                let outcome = try repository.convertInboxToApplication(request)
                lock.lock(); outcomes.append(outcome); lock.unlock()
            } catch {
                lock.lock(); failures.append(error); lock.unlock()
            }
        }
        try require(failures.isEmpty, "Concurrent Inbox conversion failed: \(failures)")
        try require(outcomes.filter { $0.status == .created }.count == 1, "Concurrent Inbox conversion created more than one Application.")
        let applicationIDs = outcomes.compactMap(\.applicationID)
        try require(applicationIDs.count == outcomes.count && Set(applicationIDs).count == 1, "Concurrent Inbox conversion returned inconsistent Application IDs.")
        let events = try repository.events(applicationID: applicationIDs[0])
        try require(events.count == 1 && events[0].type == "applied", "Concurrent Inbox conversion created duplicate Events.")

        try verifyConcurrentDistinctInboxConversions(repository: repository)
    }

    private static func verifyConcurrentDistinctInboxConversions(repository: SQLiteProjectRepository) throws {
        let first = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .safariDOM, capturedAt: "2026-11-22T01:02:03.456Z", collectionStatus: .collected,
            posting: makePosting(url: "https://www.zhipin.com/job_detail/convert-concurrent-distinct-1")
        ))
        let second = try repository.createInbox(SQLiteInboxCreateRequest(
            captureSource: .iPhoneOCR, capturedAt: "2026-11-22T01:02:04.456Z", collectionStatus: .collected,
            posting: makePosting(url: "https://www.zhipin.com/job_detail/convert-concurrent-distinct-2")
        ))
        let firstItem = try repository.inboxItem(id: first.inboxID)
        let secondItem = try repository.inboxItem(id: second.inboxID)
        let requests = try [
            makeConversionRequest(inboxID: firstItem.id, revision: requiredInboxRevision(firstItem)),
            makeConversionRequest(inboxID: secondItem.id, revision: requiredInboxRevision(secondItem)),
        ]
        let lock = NSLock()
        var outcomes: [SQLiteInboxConversionOutcome] = []
        var failures: [Error] = []
        DispatchQueue.concurrentPerform(iterations: requests.count) { index in
            do {
                let outcome = try repository.convertInboxToApplication(requests[index])
                lock.lock(); outcomes.append(outcome); lock.unlock()
            } catch {
                lock.lock(); failures.append(error); lock.unlock()
            }
        }
        try require(failures.isEmpty, "Distinct Inbox conversions failed: \(failures)")
        let applicationIDs = outcomes.compactMap(\.applicationID)
        try require(outcomes.count == 2 && outcomes.allSatisfy { $0.status == .created } && Set(applicationIDs).count == 2, "Distinct Inbox conversions did not atomically create two independent Applications.")
        let origins = try Set(applicationIDs.map { try repository.application(id: $0).postingOrigin })
        try require(origins == ["boss_capture", "iphone_ocr_capture"], "Capture source to posting_origin mapping changed during conversion.")
    }

    private static func makeConversionRequest(inboxID: String, revision: String) -> SQLiteInboxConversionRequest {
        SQLiteInboxConversionRequest(
            inboxID: inboxID, expectedInboxRevision: revision,
            assessment: ApplicationAssessment(notes: "转换测试"), tracking: appliedTracking(),
            event: ApplicationCreationEvent(date: "2026-11-21", type: "applied", detail: nil, source: "user")
        )
    }

    private static func appliedTracking() -> ApplicationTracking {
        ApplicationTracking(status: "applied", stage: nil, priority: "medium", appliedDate: "2026-11-21", lastUpdated: nil, nextFollowUp: nil, contactText: nil, sourceText: "fixture")
    }

    private static func applicationCount(containing sourceURL: String, database: ProjectDatabase) throws -> Int {
        try database.queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM applications a JOIN job_postings p ON p.id = a.posting_id WHERE p.posting_json LIKE ?", arguments: ["%\(sourceURL)%"]) ?? 0
        }
    }

    private static func requiredInboxRevision(_ item: JobInboxItem) throws -> String {
        guard let revision = InboxRevision.value(for: item) else { throw SQLiteFixtureFailure("Inbox revision could not be calculated.") }
        return revision
    }

    private static func verifyConcurrentApplicationAllocation(repository: SQLiteProjectRepository) throws {
        let lock = NSLock()
        var ids: [String] = []
        var failures: [Error] = []
        DispatchQueue.concurrentPerform(iterations: 12) { index in
            do {
                let outcome = try repository.createApplication(SQLiteApplicationCreateRequest(
                    postingOrigin: "boss_capture", posting: makePosting(url: "https://www.zhipin.com/job_detail/concurrent-\(index)"),
                    assessment: ApplicationAssessment(notes: nil), tracking: basicTracking()
                ))
                lock.lock(); ids.append(outcome.applicationID); lock.unlock()
            } catch {
                lock.lock(); failures.append(error); lock.unlock()
            }
        }
        try require(failures.isEmpty, "Concurrent Application creates failed: \(failures)")
        try require(ids.count == 12 && Set(ids).count == 12, "Concurrent ID allocation produced duplicate IDs.")
    }

    private static func makePosting(url: String) -> ApplicationPosting {
        ApplicationPosting(
            job: PostedJob(title: "SQLite 工程师", salaryText: "20-30K", locationText: "武汉", experienceText: "3-5年", educationText: "本科", description: "保留原始换行\n和 Unicode：岗位职责。", pageTags: ["SQLite"]),
            company: PostedCompany(name: "SQLite 测试公司", shortName: nil, sizeText: nil, industryText: nil, financingText: nil),
            recruiter: PostedRecruiter(name: "测试招聘者", title: "HR", companyText: nil),
            workplace: PostedWorkplace(addressText: "武汉测试地址"),
            metadata: PostingMetadata(sourceURL: url, extractedAt: "2026-11-20T03:46:32.123Z", status: "success", schemaVersion: "1.0", missingFields: [], errors: [])
        )
    }

    private static func basicTracking() -> ApplicationTracking {
        ApplicationTracking(status: "active", stage: nil, priority: "medium", appliedDate: nil, lastUpdated: nil, nextFollowUp: nil, contactText: nil, sourceText: "fixture")
    }

    private static func rawPostingJSON(_ posting: ApplicationPosting, unknownKey: String) throws -> String {
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(posting)) as! [String: Any]
        object[unknownKey] = ["retained": true, "unicode": "保留"]
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    private static func verifyMissingInboxCompatibility(fixture: URL) throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("JobPipeline-sqlite-no-inbox-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.copyItem(at: fixture, to: scratch)
        let databaseURL = scratch.appendingPathComponent("data/jobpipeline.sqlite")
        let database = try JSONLProjectImporter().import(projectRootURL: scratch, databaseURL: databaseURL)
        defer { try? database.close() }
        let loaded = try SQLiteProjectLoader().load(projectRootURL: scratch, databaseURL: databaseURL)
        try require(loaded.inboxItems.isEmpty, "Old project without Inbox must import as an empty Inbox.")
    }

    private static func addUnknownPostingFields(to rootURL: URL) throws -> ApplicationPosting {
        let applicationsURL = rootURL.appendingPathComponent("data/applications.jsonl")
        var lines = try String(contentsOf: applicationsURL, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
        var application = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as! [String: Any]
        var posting = application["posting"] as! [String: Any]
        posting["future_capture"] = ["nested": ["enabled": true], "unicode": "保留"]
        application["posting"] = posting
        lines[0] = String(data: try JSONSerialization.data(withJSONObject: application, options: [.sortedKeys]), encoding: .utf8)!
        try (lines.joined(separator: "\n") + "\n").write(to: applicationsURL, atomically: true, encoding: .utf8)
        return try JSONDecoder().decode(JobApplication.self, from: Data(lines[0].utf8)).posting
    }

    private static func addUnknownPostingFields(toInbox rootURL: URL, id: String) throws {
        let inboxURL = rootURL.appendingPathComponent("data/inbox.jsonl")
        var lines = try String(contentsOf: inboxURL, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
        guard let index = lines.firstIndex(where: { line in
            let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            return object?["id"] as? String == id
        }) else { throw SQLiteFixtureFailure("Could not locate persisted Inbox row.") }
        var item = try JSONSerialization.jsonObject(with: Data(lines[index].utf8)) as! [String: Any]
        var posting = item["posting"] as! [String: Any]
        posting["future_capture"] = ["nested": ["enabled": true], "unicode": "保留"]
        item["posting"] = posting
        lines[index] = String(data: try JSONSerialization.data(withJSONObject: item, options: [.sortedKeys]), encoding: .utf8)!
        try (lines.joined(separator: "\n") + "\n").write(to: inboxURL, atomically: true, encoding: .utf8)
    }

    private static func assertEquivalent(_ expected: JobProject, _ actual: JobProject) throws {
        try require(expected.applications == actual.applications, "Applications changed during JSONL → SQLite → model round trip.")
        try require(expected.events == actual.events, "Events changed during JSONL → SQLite → model round trip.")
        try require(expected.inboxItems == actual.inboxItems, "Inbox changed during JSONL → SQLite → model round trip.")
        try require(expected.applications.map(ApplicationRevision.value(for:)) == actual.applications.map(ApplicationRevision.value(for:)), "Application revision semantics changed.")
        try require(expected.inboxItems.map(InboxRevision.value(for:)) == actual.inboxItems.map(InboxRevision.value(for:)), "Inbox revision semantics changed.")
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw SQLiteFixtureFailure(message) }
    }
}

private struct SQLiteFixtureFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
