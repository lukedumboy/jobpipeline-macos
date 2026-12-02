import Foundation
import GRDB

/// Upgrades a project to shared Posting storage inside a migration transaction.
/// Existing databases receive an independently verified SQLite backup first.
nonisolated enum UnifiedPostingMigration {
    /// Called inside the migration's write transaction. The SQLite backup API
    /// includes committed WAL content; the source write lock prevents a
    /// concurrent writer from changing the snapshot before the schema switch.
    static func migrateWithBackup(_ db: Database) throws {
        let databases = try Row.fetchAll(db, sql: "PRAGMA database_list")
        guard let main = databases.first(where: { ($0["name"] as String?) == "main" }),
              let path: String = main["file"], !path.isEmpty else {
            throw ProjectDatabaseError.migrationFailed("共享 Posting 升级需要可备份的文件数据库")
        }
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
            .appendingPathComponent("migration-backups", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let backupURL = directory.appendingPathComponent("before-unified-postings-\(UUID().uuidString).sqlite")
        guard !FileManager.default.fileExists(atPath: backupURL.path) else {
            throw ProjectDatabaseError.migrationFailed("备份文件已存在")
        }
        var sourceConfiguration = Configuration()
        sourceConfiguration.readonly = true
        let source = try DatabaseQueue(path: path, configuration: sourceConfiguration)
        defer { try? source.close() }
        let backup = try DatabaseQueue(path: backupURL.path)
        defer { try? backup.close() }
        try source.backup(to: backup)
        try backup.read { destination in
            guard try String.fetchOne(destination, sql: "PRAGMA integrity_check") == "ok",
                  try Row.fetchAll(destination, sql: "PRAGMA foreign_key_check").isEmpty else {
                throw ProjectDatabaseError.migrationFailed("共享 Posting 升级前备份校验失败")
            }
        }
        try migrate(db)
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: "CREATE TABLE job_postings (id TEXT PRIMARY KEY NOT NULL, posting_json TEXT NOT NULL)")
        try db.execute(sql: """
            CREATE TABLE posting_migration_conflicts (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                posting_id TEXT NOT NULL REFERENCES job_postings(id) ON DELETE RESTRICT,
                inbox_id TEXT NOT NULL,
                field_path TEXT NOT NULL,
                primary_json TEXT,
                secondary_json TEXT NOT NULL
            )
            """)
        try db.execute(sql: "ALTER TABLE applications ADD COLUMN posting_id TEXT REFERENCES job_postings(id) ON DELETE RESTRICT")
        try db.execute(sql: "ALTER TABLE inbox_items ADD COLUMN posting_id TEXT REFERENCES job_postings(id) ON DELETE RESTRICT")
        let applications = try Row.fetchAll(db, sql: "SELECT id, posting_json FROM applications ORDER BY id")
        for row in applications {
            let id: String = row["id"]
            let raw: String = row["posting_json"]
            _ = try JSONDecoder().decode(ApplicationPosting.self, from: Data(raw.utf8))
            try db.execute(sql: "INSERT INTO job_postings (id, posting_json) VALUES (?, ?)", arguments: ["application:" + id, raw])
            try db.execute(sql: "UPDATE applications SET posting_id = ? WHERE id = ?", arguments: ["application:" + id, id])
        }
        let inbox = try Row.fetchAll(db, sql: "SELECT id, application_id, posting_json FROM inbox_items ORDER BY id")
        for row in inbox {
            let id: String = row["id"]
            let applicationID: String? = row["application_id"]
            let raw: String = row["posting_json"]
            _ = try JSONDecoder().decode(ApplicationPosting.self, from: Data(raw.utf8))
            let postingID: String
            if let applicationID {
                postingID = "application:" + applicationID
                guard let previous = try String.fetchOne(db, sql: "SELECT posting_json FROM job_postings WHERE id = ?", arguments: [postingID]) else {
                    throw ProjectDatabaseError.invalidDatabase("Inbox 关联的 Application 不存在")
                }
                let merged = try UnifiedPostingMerge.merge(primary: previous, secondary: raw)
                _ = try JSONDecoder().decode(ApplicationPosting.self, from: Data(merged.postingJSON.utf8))
                try db.execute(sql: "UPDATE job_postings SET posting_json = ? WHERE id = ?", arguments: [merged.postingJSON, postingID])
                for conflict in merged.conflicts {
                    try db.execute(sql: "INSERT INTO posting_migration_conflicts (posting_id, inbox_id, field_path, primary_json, secondary_json) VALUES (?, ?, ?, ?, ?)", arguments: [postingID, id, conflict.path, conflict.primaryJSON, conflict.secondaryJSON])
                }
            } else {
                postingID = "inbox:" + id
                try db.execute(sql: "INSERT INTO job_postings (id, posting_json) VALUES (?, ?)", arguments: [postingID, raw])
            }
            try db.execute(sql: "UPDATE inbox_items SET posting_id = ? WHERE id = ?", arguments: [postingID, id])
        }
        try db.execute(sql: "ALTER TABLE applications DROP COLUMN posting_json")
        try db.execute(sql: "ALTER TABLE inbox_items DROP COLUMN posting_json")
        try db.execute(sql: "CREATE INDEX applications_posting ON applications(posting_id)")
        try db.execute(sql: "CREATE INDEX inbox_items_posting ON inbox_items(posting_id)")
        for table in ["applications", "inbox_items"] {
            try db.execute(sql: "CREATE TRIGGER \(table)_posting_required_insert BEFORE INSERT ON \(table) WHEN NEW.posting_id IS NULL BEGIN SELECT RAISE(ABORT, 'posting_id required'); END")
            try db.execute(sql: "CREATE TRIGGER \(table)_posting_required_update BEFORE UPDATE OF posting_id ON \(table) WHEN NEW.posting_id IS NULL BEGIN SELECT RAISE(ABORT, 'posting_id required'); END")
        }
        try db.execute(sql: """
            CREATE TRIGGER inbox_posting_matches_application_insert BEFORE INSERT ON inbox_items
            WHEN NEW.application_id IS NOT NULL AND NOT EXISTS (
                SELECT 1 FROM applications WHERE id = NEW.application_id AND posting_id = NEW.posting_id
            ) BEGIN SELECT RAISE(ABORT, 'Inbox and Application postings differ'); END
            """)
        try db.execute(sql: """
            CREATE TRIGGER inbox_posting_matches_application_update BEFORE UPDATE OF application_id, posting_id ON inbox_items
            WHEN NEW.application_id IS NOT NULL AND NOT EXISTS (
                SELECT 1 FROM applications WHERE id = NEW.application_id AND posting_id = NEW.posting_id
            ) BEGIN SELECT RAISE(ABORT, 'Inbox and Application postings differ'); END
            """)
        try db.execute(sql: """
            CREATE TRIGGER application_posting_matches_inbox_update BEFORE UPDATE OF posting_id ON applications
            WHEN EXISTS (SELECT 1 FROM inbox_items WHERE application_id = OLD.id AND posting_id <> NEW.posting_id)
            BEGIN SELECT RAISE(ABORT, 'Inbox and Application postings differ'); END
            """)
        try db.execute(sql: """
            CREATE TRIGGER inbox_posting_cleanup AFTER DELETE ON inbox_items
            WHEN NOT EXISTS (SELECT 1 FROM inbox_items WHERE posting_id = OLD.posting_id)
             AND NOT EXISTS (SELECT 1 FROM applications WHERE posting_id = OLD.posting_id)
             AND NOT EXISTS (SELECT 1 FROM posting_migration_conflicts WHERE posting_id = OLD.posting_id)
            BEGIN DELETE FROM job_postings WHERE id = OLD.posting_id; END
            """)
        let violations = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check")
        guard violations.isEmpty else { throw ProjectDatabaseError.invalidDatabase("迁移后外键校验失败") }
    }
}
