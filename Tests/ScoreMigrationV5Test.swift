import Foundation
import GRDB

@main
struct ScoreMigrationV5Test {
    static func main() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE applications (id TEXT PRIMARY KEY, rating TEXT, notes TEXT)")
            for (index, rating) in ["A+", "A", "A-", "A−", "B+", "B", "B-", "B−", "C"].enumerated() {
                try db.execute(sql: "INSERT INTO applications VALUES (?, ?, 'preserve')", arguments: ["app_\(index)", rating])
            }
            try db.execute(sql: "INSERT INTO applications VALUES ('unrated', NULL, 'preserve')")
        }
        try queue.write { try ScoreMigrationV5.migrate($0) }
        try queue.write { try ScoreMigrationV5.migrate($0) }
        try queue.read { db in
            let scores = try Int.fetchAll(db, sql: "SELECT match_score FROM applications WHERE id LIKE 'app_%' ORDER BY id")
            precondition(scores == [95, 87, 82, 82, 77, 72, 67, 67, 55])
            let row = try Row.fetchOne(db, sql: "SELECT match_score, score_origin, eligibility, rating_policy_version, notes FROM applications WHERE id = 'unrated'")!
            precondition((row["match_score"] as Int?) == nil && (row["score_origin"] as String?) == nil && (row["eligibility"] as String?) == nil && (row["rating_policy_version"] as Int?) == nil && (row["notes"] as String?) == "preserve")
        }
        do { try queue.write { try $0.execute(sql: "UPDATE applications SET match_score = 101") }; fatalError("invalid score accepted") } catch is DatabaseError { }
        let invalid = try DatabaseQueue()
        try invalid.write { db in try db.execute(sql: "CREATE TABLE applications (id TEXT PRIMARY KEY, rating TEXT, notes TEXT); INSERT INTO applications VALUES ('bad', 'D', 'preserve')") }
        do { try invalid.write { try ScoreMigrationV5.migrate($0) }; fatalError("unknown rating accepted") } catch ScoreMigrationV5.MigrationError.unknownRating { }
        let stillOriginal = try invalid.read { db in try String.fetchOne(db, sql: "SELECT rating FROM applications WHERE id = 'bad'") }
        precondition(stillOriginal == "D")
        try verifyAutomaticUpgrade()
        print("Score v5 isolated migration tests passed")
    }

    private static func verifyAutomaticUpgrade() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ScoreV5-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        for (name, rating) in [("v4", "A+"), ("already-v5", "A+"), ("invalid-v4", "D")] {
            let url = directory.appendingPathComponent(name + ".sqlite")
            let database = try ProjectDatabase(url: url, createIfMissing: true)
            let migrator = DatabaseMigrations.makeMigrator(backupSharedPostings: false)
            try migrator.migrate(database.queue, upTo: DatabaseMigrations.sharedPostings)
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO job_postings VALUES ('posting', '{}')")
                try db.execute(sql: """
                    INSERT INTO applications (id, schema_version, posting_origin, posting_id, rating, notes, status, priority)
                    VALUES ('app_1', '2.0', 'fixture', 'posting', ?, 'preserved', 'active', 'medium')
                    """, arguments: [rating])
                if name == "already-v5" {
                    try ScoreMigrationV5.migrate(db)
                    try db.execute(sql: "UPDATE applications SET match_score = 73, score_origin = 'evaluated'")
                }
            }
            try database.close()

            if name == "invalid-v4" {
                do {
                    _ = try ProjectDatabase.openExisting(url: url, writable: true)
                    fatalError("Invalid legacy rating did not block the upgrade")
                } catch ProjectDatabaseError.migrationFailed { }
                let unchanged = try ProjectDatabase.openExisting(url: url, writable: false)
                defer { try? unchanged.close() }
                try unchanged.queue.read { db in
                    let columns = try db.columns(in: "applications")
                    let storedRating = try String.fetchOne(db, sql: "SELECT rating FROM applications")
                    precondition(!columns.contains { $0.name == "match_score" } && storedRating == "D")
                }
                continue
            }

            for _ in 0..<2 {
                let upgraded = try ProjectDatabase.openExisting(url: url, writable: true)
                defer { try? upgraded.close() }
                let completed = try upgraded.queue.read { try migrator.hasCompletedMigrations($0) }
                precondition(completed)
                try upgraded.checkIntegrity()
                let row = try upgraded.queue.read { try Row.fetchOne($0, sql: "SELECT * FROM applications")! }
                precondition((row["match_score"] as Int) == (name == "already-v5" ? 73 : 95))
                precondition((row["score_origin"] as String) == (name == "already-v5" ? "evaluated" : "legacy_mapped"))
                precondition((row["rating"] as String) == "A+" && (row["notes"] as String) == "preserved")
                do {
                    try upgraded.queue.write { try $0.execute(sql: "UPDATE applications SET rating = 'B'") }
                    fatalError("Legacy Rating write was accepted after opening")
                } catch is DatabaseError { }
            }
        }
    }
}
