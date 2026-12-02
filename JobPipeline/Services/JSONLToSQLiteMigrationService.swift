import CryptoKit
import Foundation
import GRDB

/// Coordinates a one-way JSONL-to-SQLite storage switch for one project.
///
/// The marker is deliberately the final write. A failure before that point
/// leaves the original JSONL project usable. A failure after the database has
/// been moved, but before the marker commit, leaves an unmarked database for
/// explicit inspection rather than deleting possible recovery data.
enum ProjectMigrationError: LocalizedError, Equatable {
    case existingStorageMarker
    case existingSQLiteArtifacts([String])
    case temporaryArtifacts([String])
    case sourceChanged
    case backupFailed(String)
    case validationFailed(String)
    case markerCommitFailed(String)
    case postCommitValidationFailed(String)
    case injectedFailure(String)

    var errorDescription: String? {
        switch self {
        case .existingStorageMarker:
            "项目已经存在 data/storage.json；迁移器不会覆盖现有存储格式标记。"
        case let .existingSQLiteArtifacts(names):
            "目标 SQLite 文件已存在：\(names.joined(separator: ", "))。迁移器不会覆盖它。"
        case let .temporaryArtifacts(names):
            "发现上次迁移遗留的临时数据库：\(names.joined(separator: ", "))。请先人工检查。"
        case .sourceChanged:
            "迁移期间检测到源 JSONL 或 Schema 文件发生变化；未切换存储格式。"
        case let .backupFailed(message):
            "创建迁移备份失败：\(message)"
        case let .validationFailed(message):
            "SQLite 迁移验证失败：\(message)"
        case let .markerCommitFailed(message):
            "SQLite 数据库已准备，但提交 storage.json 失败：\(message)。项目仍未切换，请勿删除现有文件。"
        case let .postCommitValidationFailed(message):
            "storage.json 已提交，项目已切换为 SQLite，但最终重新打开验证失败：\(message)。请勿删除 storage.json 或回退到 JSONL。"
        case let .injectedFailure(message):
            "迁移演练注入失败：\(message)"
        }
    }
}

struct ProjectMigrationFileFingerprint: Codable, Equatable {
    let relativePath: String
    let sha256: String
    let byteCount: Int
}

struct ProjectMigrationBackupManifest: Codable, Equatable {
    let formatVersion: Int
    let createdAt: String
    let sourceFiles: [ProjectMigrationFileFingerprint]
}

struct ProjectMigrationResult: Equatable {
    let backupURL: URL
    let databaseURL: URL
    let sourceFiles: [ProjectMigrationFileFingerprint]
}

/// Test-only hooks make failure handling executable without weakening the
/// production sequence. They are internal and default to no-ops.
struct ProjectMigrationHooks {
    var beforeBackup: () throws -> Void = {}
    var afterBackup: () throws -> Void = {}
    var afterTemporaryDatabaseClosed: (URL) throws -> Void = { _ in }
    var beforeMarkerCommit: () throws -> Void = {}
}

struct JSONLToSQLiteMigrationService {
    static let backupDirectoryName = "migration-backups"
    private static let temporaryPrefix = ".jobpipeline-migration-"

    private let fileManager: FileManager
    private let now: () -> Date
    private let makeUUID: () -> UUID
    private let hooks: ProjectMigrationHooks

    init(
        fileManager: FileManager = .default,
        now: @escaping () -> Date = Date.init,
        makeUUID: @escaping () -> UUID = UUID.init,
        hooks: ProjectMigrationHooks = ProjectMigrationHooks()
    ) {
        self.fileManager = fileManager
        self.now = now
        self.makeUUID = makeUUID
        self.hooks = hooks
    }

    func migrate(projectRootURL: URL) throws -> ProjectMigrationResult {
        let dataURL = projectRootURL.appendingPathComponent("data", isDirectory: true)
        let markerURL = dataURL.appendingPathComponent(ProjectStorage.markerFileName)
        guard !fileManager.fileExists(atPath: markerURL.path(percentEncoded: false)) else {
            throw ProjectMigrationError.existingStorageMarker
        }
        try ProjectValidator.validate(rootURL: projectRootURL)

        let sourceURLs = try migrationSourceURLs(rootURL: projectRootURL)
        let sourceFiles = try fingerprints(for: sourceURLs, rootURL: projectRootURL)
        _ = try ProjectLoader().load(rootURL: projectRootURL)

        let finalDatabaseURL = dataURL.appendingPathComponent(SQLiteProjectStorageConfiguration.v1.databaseFile)
        try rejectExistingSQLiteArtifacts(in: dataURL)
        try rejectTemporaryArtifacts(in: dataURL)

        do {
            try hooks.beforeBackup()
        } catch let error as ProjectMigrationError {
            throw error
        } catch {
            throw ProjectMigrationError.backupFailed(error.localizedDescription)
        }
        let backupURL = try createBackup(
            sourceURLs: sourceURLs,
            fingerprints: sourceFiles,
            rootURL: projectRootURL,
            dataURL: dataURL
        )
        try ensureSourceUnchanged(sourceFiles, rootURL: projectRootURL)
        try hooks.afterBackup()
        try ensureSourceUnchanged(sourceFiles, rootURL: projectRootURL)

        let temporaryDatabaseURL = dataURL.appendingPathComponent(
            "\(Self.temporaryPrefix)\(makeUUID().uuidString).sqlite"
        )
        var database: ProjectDatabase?
        do {
            database = try JSONLProjectImporter().import(projectRootURL: projectRootURL, databaseURL: temporaryDatabaseURL)
            guard let activeDatabase = database else { throw ProjectMigrationError.validationFailed("临时数据库未创建") }
            try validate(projectRootURL: projectRootURL, database: activeDatabase)
            try ensureSourceUnchanged(sourceFiles, rootURL: projectRootURL)
            try activeDatabase.close()
            database = nil
            try requireNoSQLiteCompanions(for: temporaryDatabaseURL)

            try hooks.afterTemporaryDatabaseClosed(temporaryDatabaseURL)
            try validateClosedDatabase(projectRootURL: projectRootURL, databaseURL: temporaryDatabaseURL)
            try ensureSourceUnchanged(sourceFiles, rootURL: projectRootURL)

            try fileManager.moveItem(at: temporaryDatabaseURL, to: finalDatabaseURL)
            try hooks.beforeMarkerCommit()
            try ensureSourceUnchanged(sourceFiles, rootURL: projectRootURL)
            guard !fileManager.fileExists(atPath: markerURL.path(percentEncoded: false)) else {
                throw ProjectMigrationError.existingStorageMarker
            }
            do {
                try JSONEncoder().encode(SQLiteProjectStorageConfiguration.v1).write(to: markerURL, options: .atomic)
            } catch {
                throw ProjectMigrationError.markerCommitFailed(error.localizedDescription)
            }

            // The marker has committed the one-way switch. Do not remove it if
            // this final reopening fails: later SQLite writes must never be
            // discarded by an automatic rollback.
            do {
                _ = try ProjectStorage.resolve(rootURL: projectRootURL)
                try validateClosedDatabase(projectRootURL: projectRootURL, databaseURL: finalDatabaseURL)
            } catch {
                throw ProjectMigrationError.postCommitValidationFailed(error.localizedDescription)
            }
            return ProjectMigrationResult(backupURL: backupURL, databaseURL: finalDatabaseURL, sourceFiles: sourceFiles)
        } catch let error as ProjectMigrationError {
            if let database { try? database.close() }
            throw error
        } catch {
            if let database { try? database.close() }
            throw ProjectMigrationError.validationFailed(error.localizedDescription)
        }
    }

    private func migrationSourceURLs(rootURL: URL) throws -> [URL] {
        let required = [
            "data/applications.jsonl",
            "data/events.jsonl",
            "schema/application.schema.json",
            "schema/event.schema.json",
        ]
        let optional = ["data/inbox.jsonl", "schema/inbox.schema.json"]
        let urls = required.map { rootURL.appendingPathComponent($0) }
        let missing = urls.filter { !fileManager.fileExists(atPath: $0.path(percentEncoded: false)) }
        guard missing.isEmpty else {
            throw ProjectError.invalidProject(missing: missing.map { $0.path(percentEncoded: false) })
        }
        return urls + optional.map { rootURL.appendingPathComponent($0) }
            .filter { fileManager.fileExists(atPath: $0.path(percentEncoded: false)) }
    }

    private func fingerprints(for urls: [URL], rootURL: URL) throws -> [ProjectMigrationFileFingerprint] {
        try urls.map { url in
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                throw ProjectMigrationError.backupFailed("无法读取 \(relativePath(url, rootURL: rootURL))")
            }
            return ProjectMigrationFileFingerprint(
                relativePath: relativePath(url, rootURL: rootURL),
                sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                byteCount: data.count
            )
        }.sorted { $0.relativePath < $1.relativePath }
    }

    private func ensureSourceUnchanged(_ expected: [ProjectMigrationFileFingerprint], rootURL: URL) throws {
        let urls = expected.map { rootURL.appendingPathComponent($0.relativePath) }
        let current = try fingerprints(for: urls, rootURL: rootURL)
        guard current == expected else { throw ProjectMigrationError.sourceChanged }
    }

    private func createBackup(
        sourceURLs: [URL],
        fingerprints: [ProjectMigrationFileFingerprint],
        rootURL: URL,
        dataURL: URL
    ) throws -> URL {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let name = "jsonl-to-sqlite-\(formatter.string(from: now()).replacingOccurrences(of: ":", with: "-"))-\(makeUUID().uuidString)"
        let backupURL = dataURL.appendingPathComponent(Self.backupDirectoryName, isDirectory: true).appendingPathComponent(name, isDirectory: true)
        guard !fileManager.fileExists(atPath: backupURL.path(percentEncoded: false)) else {
            throw ProjectMigrationError.backupFailed("备份目录已经存在：\(backupURL.lastPathComponent)")
        }
        do {
            try fileManager.createDirectory(at: backupURL.appendingPathComponent("source", isDirectory: true), withIntermediateDirectories: true)
            for url in sourceURLs {
                let destination = backupURL.appendingPathComponent("source").appendingPathComponent(relativePath(url, rootURL: rootURL))
                try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fileManager.copyItem(at: url, to: destination)
            }
            let manifest = ProjectMigrationBackupManifest(formatVersion: 1, createdAt: ISO8601DateFormatter().string(from: now()), sourceFiles: fingerprints)
            try JSONEncoder().encode(manifest).write(to: backupURL.appendingPathComponent("manifest.json"), options: .atomic)
            return backupURL
        } catch {
            throw ProjectMigrationError.backupFailed(error.localizedDescription)
        }
    }

    private func rejectExistingSQLiteArtifacts(in dataURL: URL) throws {
        let names = ["jobpipeline.sqlite", "jobpipeline.sqlite-wal", "jobpipeline.sqlite-shm"]
            .filter { fileManager.fileExists(atPath: dataURL.appendingPathComponent($0).path(percentEncoded: false)) }
        guard names.isEmpty else { throw ProjectMigrationError.existingSQLiteArtifacts(names) }
    }

    private func rejectTemporaryArtifacts(in dataURL: URL) throws {
        let names = try fileManager.contentsOfDirectory(atPath: dataURL.path(percentEncoded: false))
            .filter { $0.hasPrefix(Self.temporaryPrefix) }
        guard names.isEmpty else { throw ProjectMigrationError.temporaryArtifacts(names.sorted()) }
    }

    /// The database is closed before promotion. We deliberately refuse to
    /// move a WAL/SHM pair independently because that could produce a subtly
    /// incomplete final database. Current ProjectDatabase uses the default
    /// rollback journal, so companions normally do not exist.
    private func requireNoSQLiteCompanions(for databaseURL: URL) throws {
        let companions = ["\(databaseURL.lastPathComponent)-wal", "\(databaseURL.lastPathComponent)-shm"]
            .filter { fileManager.fileExists(atPath: databaseURL.deletingLastPathComponent().appendingPathComponent($0).path(percentEncoded: false)) }
        guard companions.isEmpty else {
            throw ProjectMigrationError.validationFailed("临时 SQLite 关闭后仍存在 WAL/SHM：\(companions.joined(separator: ", "))")
        }
    }

    private func validateClosedDatabase(projectRootURL: URL, databaseURL: URL) throws {
        let database: ProjectDatabase
        do {
            database = try ProjectDatabase(url: databaseURL, createIfMissing: false)
        } catch {
            throw ProjectMigrationError.validationFailed("无法重新打开临时数据库：\(error.localizedDescription)")
        }
        defer { try? database.close() }
        try validate(projectRootURL: projectRootURL, database: database)
    }

    private func validate(projectRootURL: URL, database: ProjectDatabase) throws {
        do {
            let source = try ProjectLoader().load(rootURL: projectRootURL)
            try database.checkIntegrity()
            let imported = try SQLiteProjectLoader().load(projectRootURL: projectRootURL, database: database)
            let unified = try database.hasTable(named: "job_postings")
            let oldApplications = source.applications.sorted(by: { $0.id < $1.id })
            let newApplications = imported.applications.sorted(by: { $0.id < $1.id })
            let oldInbox = source.inboxItems.sorted(by: { $0.id < $1.id })
            let newInbox = imported.inboxItems.sorted(by: { $0.id < $1.id })
            let applicationsMatch = oldApplications.count == newApplications.count && zip(oldApplications, newApplications).allSatisfy { old, new in
                old.id == new.id && old.schemaVersion == new.schemaVersion && old.postingOrigin == new.postingOrigin && old.assessment == new.assessment && old.tracking == new.tracking && (unified || old.posting == new.posting)
            }
            let inboxMatch = oldInbox.count == newInbox.count && zip(oldInbox, newInbox).allSatisfy { old, new in
                old.id == new.id && old.schemaVersion == new.schemaVersion && old.captureSource == new.captureSource && old.capturedAt == new.capturedAt && old.collectionStatus == new.collectionStatus && old.applicationID == new.applicationID && (unified || old.posting == new.posting)
            }
            guard applicationsMatch,
                  source.events.sorted(by: { $0.id < $1.id }) == imported.events.sorted(by: { $0.id < $1.id }),
                  inboxMatch else {
                throw ProjectMigrationError.validationFailed("业务模型字段、ID 或关联与 JSONL 源不一致")
            }
            try validateRawPostings(projectRootURL: projectRootURL, database: database, source: source, unified: unified)
        } catch let error as ProjectMigrationError {
            throw error
        } catch {
            throw ProjectMigrationError.validationFailed(error.localizedDescription)
        }
    }

    private func validateRawPostings(projectRootURL: URL, database: ProjectDatabase, source: JobProject, unified: Bool) throws {
        let (sourceApplications, sourceRatings) = try rawPostingJSON(at: projectRootURL.appendingPathComponent("data/applications.jsonl"))
        let inboxURL = projectRootURL.appendingPathComponent("data/inbox.jsonl")
        let sourceInbox = fileManager.fileExists(atPath: inboxURL.path(percentEncoded: false)) ? try rawPostingJSON(at: inboxURL).postings : [:]
        let imported = try database.queue.read { db -> (applications: [String: String], inbox: [String: String], ratings: [String: String]) in
            let applicationSQL = unified ? "SELECT a.id, p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id" : "SELECT id, posting_json FROM applications"
            let inboxSQL = unified ? "SELECT i.id, p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id" : "SELECT id, posting_json FROM inbox_items"
            let applications = try Row.fetchAll(db, sql: applicationSQL)
                .reduce(into: [String: String]()) { result, row in result[try SQLiteProjectLoader.value(row, "id")] = try SQLiteProjectLoader.value(row, "posting_json") }
            let inbox = try Row.fetchAll(db, sql: inboxSQL)
                .reduce(into: [String: String]()) { result, row in result[try SQLiteProjectLoader.value(row, "id")] = try SQLiteProjectLoader.value(row, "posting_json") }
            let ratings = try Row.fetchAll(db, sql: "SELECT id, rating FROM applications WHERE rating IS NOT NULL")
                .reduce(into: [String: String]()) { result, row in result[try SQLiteProjectLoader.value(row, "id")] = try SQLiteProjectLoader.value(row, "rating") }
            return (applications, inbox, ratings)
        }
        guard sourceRatings == imported.ratings else {
            throw ProjectMigrationError.validationFailed("历史 Rating 与源 JSONL 不一致")
        }
        if unified {
            var expectedApplications = sourceApplications
            var conflicts: [(String, String, UnifiedPostingMergeResult.Conflict)] = []
            for item in source.inboxItems.sorted(by: { $0.id < $1.id }) {
                guard let applicationID = item.applicationID else { continue }
                guard let primary = expectedApplications[applicationID], let secondary = sourceInbox[item.id] else {
                    throw ProjectMigrationError.validationFailed("Inbox Posting 关联不完整")
                }
                let result = try UnifiedPostingMerge.merge(primary: primary, secondary: secondary)
                expectedApplications[applicationID] = result.postingJSON
                conflicts.append(contentsOf: result.conflicts.map { ("application:" + applicationID, item.id, $0) })
            }
            var expectedInbox = sourceInbox
            for item in source.inboxItems {
                if let applicationID = item.applicationID { expectedInbox[item.id] = expectedApplications[applicationID] }
            }
            func canonical(_ value: String) throws -> String {
                let object = try JSONSerialization.jsonObject(with: Data(value.utf8))
                return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
            }
            func same(_ expected: [String: String], _ actual: [String: String]) throws -> Bool {
                guard Set(expected.keys) == Set(actual.keys) else { return false }
                for (id, value) in expected {
                    guard let other = actual[id], try canonical(value) == canonical(other) else { return false }
                }
                return true
            }
            guard try same(expectedApplications, imported.applications), try same(expectedInbox, imported.inbox) else {
                throw ProjectMigrationError.validationFailed("共享 Posting 与源数据合并结果不一致")
            }
            let stored = try database.queue.read { db in try Row.fetchAll(db, sql: "SELECT posting_id, inbox_id, field_path, primary_json, secondary_json FROM posting_migration_conflicts ORDER BY id") }
            guard stored.count == conflicts.count else { throw ProjectMigrationError.validationFailed("Posting 冲突记录数量不一致") }
            for (row, expected) in zip(stored, conflicts) {
                let postingID: String = row["posting_id"], inboxID: String = row["inbox_id"], path: String = row["field_path"]
                let primary: String? = row["primary_json"]
                let secondary: String = row["secondary_json"]
                guard postingID == expected.0, inboxID == expected.1, path == expected.2.path, primary == expected.2.primaryJSON, secondary == expected.2.secondaryJSON else {
                    throw ProjectMigrationError.validationFailed("Posting 冲突记录不一致")
                }
            }
            return
        }
        guard sourceApplications == imported.applications, sourceInbox == imported.inbox else {
            throw ProjectMigrationError.validationFailed("Posting JSON（包括未知字段）与源 JSONL 不一致")
        }
    }

    private func rawPostingJSON(at url: URL) throws -> (postings: [String: String], ratings: [String: String]) {
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw ProjectMigrationError.validationFailed("无法读取 \(url.lastPathComponent)")
        }
        var result: [String: String] = [:]
        var ratings: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let id = object["id"] as? String,
                  let posting = object["posting"],
                  JSONSerialization.isValidJSONObject(posting),
                  let encoded = try? JSONSerialization.data(withJSONObject: posting, options: [.sortedKeys, .withoutEscapingSlashes]),
                  result[id] == nil else {
                throw ProjectMigrationError.validationFailed("\(url.lastPathComponent) 的 Posting JSON 无效")
            }
            result[id] = String(decoding: encoded, as: UTF8.self)
            ratings[id] = (object["assessment"] as? [String: Any])?["rating"] as? String
        }
        return (result, ratings)
    }

    private func relativePath(_ url: URL, rootURL: URL) -> String {
        var root = rootURL.standardizedFileURL.path(percentEncoded: false)
        while root.hasSuffix("/") { root.removeLast() }
        let path = url.standardizedFileURL.path(percentEncoded: false)
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : url.lastPathComponent
    }
}
