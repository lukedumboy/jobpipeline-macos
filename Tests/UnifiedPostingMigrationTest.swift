import Foundation
import GRDB

@main
struct UnifiedPostingMigrationTest {
    static func main() throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try db.execute(sql: "PRAGMA foreign_keys = ON") }
        let queue = try DatabaseQueue(configuration: configuration)
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE applications (id TEXT PRIMARY KEY NOT NULL, posting_json TEXT NOT NULL)")
            try db.execute(sql: "CREATE TABLE inbox_items (id TEXT PRIMARY KEY NOT NULL, application_id TEXT REFERENCES applications(id), posting_json TEXT NOT NULL)")
            try db.execute(sql: "CREATE TABLE events (id TEXT PRIMARY KEY, application_id TEXT REFERENCES applications(id))")
            let application = #"{"job":{"title":"工程师","description":"原始JD"},"company":{"name":null},"recruiter":{},"workplace":{},"metadata":{"missing_fields":[],"errors":[]},"future":{"left":1,"conflict":"旧"}}"#
            let inbox = #"{"job":{"title":"工程师","description":"另一份JD"},"company":{"name":"示例科技"},"recruiter":{},"workplace":{},"metadata":{"missing_fields":[],"errors":[]},"future":{"right":2,"conflict":"新"}}"#
            try db.execute(sql: "INSERT INTO applications VALUES (?, ?), (?, ?)", arguments: ["app_1", application, "app_2", application])
            try db.execute(sql: "INSERT INTO inbox_items VALUES (?, ?, ?), (?, NULL, ?)", arguments: ["inbox_1", "app_1", inbox, "inbox_2", inbox])
            try db.execute(sql: "INSERT INTO events VALUES ('evt_1', 'app_1')")
        }
        try queue.write { db in try UnifiedPostingMigration.migrate(db) }
        try queue.read { db in
            let shared = try String.fetchOne(db, sql: "SELECT posting_id FROM applications WHERE id = 'app_1'")
            let inboxShared = try String.fetchOne(db, sql: "SELECT posting_id FROM inbox_items WHERE id = 'inbox_1'")
            let postingCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job_postings")
            let conflictCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM posting_migration_conflicts")
            precondition(shared == inboxShared && postingCount == 3 && (conflictCount ?? 0) >= 2)
            let raw = try String.fetchOne(db, sql: "SELECT posting_json FROM job_postings WHERE id = ?", arguments: [shared])!
            let object = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as! [String: Any]
            precondition((object["company"] as! [String: Any])["name"] as? String == "示例科技")
            precondition((object["future"] as! [String: Any])["right"] as? Int == 2)
            let eventCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM events")
            let violations = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check")
            precondition(eventCount == 1 && violations.isEmpty)
        }
        try queue.write { db in
            try db.execute(sql: "DELETE FROM inbox_items WHERE id = 'inbox_1'")
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job_postings WHERE id = 'application:app_1'")
            precondition(count == 1)
        }
        let failing = try DatabaseQueue()
        try failing.write { db in
            try db.execute(sql: "CREATE TABLE applications (id TEXT PRIMARY KEY, posting_json TEXT NOT NULL)")
            try db.execute(sql: "CREATE TABLE inbox_items (id TEXT PRIMARY KEY, application_id TEXT, posting_json TEXT NOT NULL)")
            let valid = #"{"job":{},"company":{},"recruiter":{},"workplace":{},"metadata":{"missing_fields":[],"errors":[]}}"#
            try db.execute(sql: "INSERT INTO applications VALUES ('app_1', ?)", arguments: [valid])
            try db.execute(sql: "INSERT INTO inbox_items VALUES ('inbox_1', 'app_1', 'invalid')")
        }
        do {
            try failing.write { db in try UnifiedPostingMigration.migrate(db) }
            fatalError("Invalid legacy JSON must abort migration")
        } catch is DecodingError { }
        try failing.read { db in
            let tables = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'job_postings'")
            let original = try String.fetchOne(db, sql: "SELECT posting_json FROM inbox_items WHERE id = 'inbox_1'")
            precondition(tables == 0 && original == "invalid")
        }
        print("Unified Posting isolated migration test passed")
    }
}
