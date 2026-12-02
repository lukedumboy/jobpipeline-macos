import Foundation
import GRDB

/// Errors reported by the SQLite storage implementation. ProjectStore selects
/// this storage only for projects explicitly marked as SQLite projects.
enum ProjectDatabaseError: LocalizedError, Equatable {
    case databaseAlreadyExists
    case missingDatabase
    case migrationFailed(String)
    case invalidDatabase(String)

    var displayMessage: String {
        switch self {
        case .databaseAlreadyExists:
            String(localized: "error.database.exists")
        case .missingDatabase:
            String(localized: "error.database.missing")
        case let .migrationFailed(message):
            String(localized: "error.database.migration", defaultValue: "Could not upgrade the SQLite database: \(message)")
        case let .invalidDatabase(message):
            String(localized: "error.database.integrity", defaultValue: "SQLite integrity check failed: \(message)")
        }
    }

    var errorDescription: String? {
        switch self {
        case .databaseAlreadyExists:
            "目标 SQLite 数据库已存在；导入器不会覆盖已有数据库。"
        case .missingDatabase:
            "未找到 SQLite 数据库。"
        case let .migrationFailed(message):
            "SQLite 数据库升级失败：\(message)"
        case let .invalidDatabase(message):
            "SQLite 数据库校验失败：\(message)"
        }
    }
}

/// Wraps the GRDB queue used by runtime projects and the historical importer.
final class ProjectDatabase {
    let url: URL
    let queue: DatabaseQueue
    let isReadOnly: Bool

    init(url: URL, createIfMissing: Bool, readOnly: Bool = false) throws {
        if !createIfMissing,
           !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            throw ProjectDatabaseError.missingDatabase
        }

        var configuration = Configuration()
        configuration.readonly = readOnly
        configuration.prepareDatabase { database in
            try database.execute(sql: "PRAGMA foreign_keys = ON")
        }
        self.url = url
        self.isReadOnly = readOnly
        self.queue = try DatabaseQueue(path: url.path(percentEncoded: false), configuration: configuration)
    }

    /// Opens an existing project database using its actual write capability.
    /// Writable projects always run the registered migrations before loading;
    /// read-only projects never attempt a migration and remain compatible with
    /// an older schema for the data that it already contains.
    static func openExisting(url: URL, writable: Bool) throws -> ProjectDatabase {
        let database = try ProjectDatabase(url: url, createIfMissing: false, readOnly: !writable)
        guard writable else { return database }
        do {
            try database.migrate()
            return database
        } catch {
            try? database.close()
            throw ProjectDatabaseError.migrationFailed(error.localizedDescription)
        }
    }

    func migrate(backupSharedPostings: Bool = true) throws {
        guard !isReadOnly else {
            throw ProjectDatabaseError.migrationFailed("当前项目为只读，无法写入数据库迁移。")
        }
        try DatabaseMigrations.makeMigrator(backupSharedPostings: backupSharedPostings).migrate(queue)
    }

    func checkIntegrity() throws {
        try queue.read { database in
            let integrity = try String.fetchOne(database, sql: "PRAGMA integrity_check")
            guard integrity == "ok" else {
                throw ProjectDatabaseError.invalidDatabase("integrity_check: \(integrity ?? "无结果")")
            }
            let foreignKeyViolations = try Row.fetchAll(database, sql: "PRAGMA foreign_key_check")
            guard foreignKeyViolations.isEmpty else {
                throw ProjectDatabaseError.invalidDatabase("foreign_key_check 返回 \(foreignKeyViolations.count) 条记录")
            }
        }
    }

    func hasTable(named name: String) throws -> Bool {
        try queue.read { database in
            try Bool.fetchOne(
                database,
                sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?)",
                arguments: [name]
            ) ?? false
        }
    }

    /// SQLite's connection-aware change counter. Unlike filesystem timestamps,
    /// this changes when another connection commits to the same database.
    func dataVersion() throws -> Int {
        try queue.read { database in
            try Int.fetchOne(database, sql: "PRAGMA data_version") ?? 0
        }
    }

    func close() throws {
        try queue.close()
    }
}
