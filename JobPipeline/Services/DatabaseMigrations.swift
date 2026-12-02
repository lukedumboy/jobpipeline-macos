import Foundation
import GRDB

enum DatabaseMigrations {
    static let sharedPostings = "v4_shared_postings"
    static let percentageScores = "v5_percentage_scores"

    static func makeMigrator(backupSharedPostings: Bool = true) -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { database in
            try database.execute(sql: """
                CREATE TABLE applications (
                    id TEXT PRIMARY KEY NOT NULL,
                    schema_version TEXT NOT NULL CHECK(schema_version = '2.0'),
                    posting_origin TEXT NOT NULL CHECK(length(trim(posting_origin)) > 0),
                    posting_json TEXT NOT NULL,
                    rating TEXT,
                    notes TEXT,
                    status TEXT NOT NULL CHECK(status IN ('applied', 'active', 'offer', 'rejected', 'paused', 'withdrawn')),
                    stage TEXT,
                    priority TEXT NOT NULL CHECK(priority IN ('high', 'medium', 'low', 'watch')),
                    applied_date TEXT,
                    last_updated TEXT,
                    next_follow_up TEXT,
                    contact_text TEXT,
                    source_text TEXT
                )
                """)

            try database.execute(sql: """
                CREATE TABLE events (
                    id TEXT PRIMARY KEY NOT NULL,
                    application_id TEXT NOT NULL REFERENCES applications(id) ON DELETE RESTRICT,
                    date TEXT NOT NULL,
                    type TEXT NOT NULL CHECK(length(trim(type)) > 0),
                    detail TEXT,
                    source TEXT NOT NULL CHECK(length(trim(source)) > 0)
                )
                """)

            try database.execute(sql: """
                CREATE TABLE inbox_items (
                    id TEXT PRIMARY KEY NOT NULL,
                    schema_version TEXT NOT NULL CHECK(schema_version = '1.0'),
                    capture_source TEXT NOT NULL CHECK(capture_source IN ('safari_dom', 'iphone_ocr')),
                    captured_at TEXT NOT NULL,
                    collection_status TEXT NOT NULL CHECK(collection_status IN ('collected', 'reviewed', 'dismissed')),
                    application_id TEXT REFERENCES applications(id) ON DELETE RESTRICT,
                    posting_json TEXT NOT NULL
                )
                """)

            try database.execute(sql: "CREATE INDEX events_application_date ON events(application_id, date DESC, id DESC)")
            try database.execute(sql: "CREATE INDEX applications_last_updated ON applications(last_updated DESC, id)")
            try database.execute(sql: "CREATE INDEX inbox_items_captured_at ON inbox_items(captured_at DESC, id)")
            try database.execute(sql: "CREATE INDEX inbox_items_application ON inbox_items(application_id)")
        }
        migrator.registerMigration("v2") { database in
            try database.execute(sql: """
                CREATE TABLE career_context (
                    singleton_id INTEGER PRIMARY KEY NOT NULL CHECK(singleton_id = 1),
                    revision TEXT NOT NULL UNIQUE,
                    profile_json TEXT NOT NULL,
                    policy_json TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                )
                """)

            try database.execute(sql: """
                CREATE TABLE career_events (
                    id TEXT PRIMARY KEY NOT NULL,
                    context_id INTEGER NOT NULL DEFAULT 1 REFERENCES career_context(singleton_id) ON DELETE RESTRICT,
                    revision TEXT NOT NULL,
                    type TEXT NOT NULL CHECK(type IN ('initialized', 'patched', 'entry_deleted')),
                    actor TEXT NOT NULL CHECK(actor IN ('user', 'ai')),
                    occurred_at TEXT NOT NULL,
                    payload_json TEXT NOT NULL
                )
                """)

            try database.execute(sql: """
                CREATE TABLE career_write_requests (
                    idempotency_key TEXT PRIMARY KEY NOT NULL,
                    request_fingerprint TEXT NOT NULL,
                    outcome_json TEXT NOT NULL,
                    created_at TEXT NOT NULL
                )
                """)
            try database.execute(sql: "CREATE INDEX career_events_occurred_at ON career_events(occurred_at DESC, id DESC)")
        }
        migrator.registerMigration("v3") { database in
            try database.execute(sql: """
                CREATE TABLE event_deletion_requests (
                    idempotency_key TEXT PRIMARY KEY NOT NULL,
                    request_json TEXT NOT NULL,
                    outcome_json TEXT NOT NULL
                )
                """)
        }
        migrator.registerMigration(sharedPostings) { database in
            if backupSharedPostings {
                try UnifiedPostingMigration.migrateWithBackup(database)
            } else {
                try UnifiedPostingMigration.migrate(database)
            }
        }
        migrator.registerMigration(percentageScores) { database in
            try ScoreMigrationV5.migrate(database)
        }
        migrator.registerMigration("v6_career_documents") { database in
            try database.execute(sql: """
                CREATE TABLE career_documents (
                    id TEXT PRIMARY KEY NOT NULL,
                    title TEXT NOT NULL CHECK(length(trim(title)) > 0),
                    content_markdown TEXT NOT NULL,
                    revision TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                CREATE INDEX career_documents_updated_at ON career_documents(updated_at DESC, id ASC);
                """)
        }
        return migrator
    }
}
