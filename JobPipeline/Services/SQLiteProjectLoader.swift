import Foundation
import GRDB

/// Reads a SQLite project database back into the unchanged in-memory business
/// models. ProjectStore uses this loader for projects explicitly marked as SQLite.
struct SQLiteProjectLoader {
    func load(projectRootURL: URL, databaseURL: URL) throws -> JobProject {
        let database = try ProjectDatabase(url: databaseURL, createIfMissing: false)
        defer { try? database.close() }
        return try load(projectRootURL: projectRootURL, database: database)
    }

    /// ProjectStore keeps this database open for an active SQLite project so
    /// read snapshots and write transactions share one explicit lifecycle.
    func load(projectRootURL: URL, database: ProjectDatabase) throws -> JobProject {
        try database.checkIntegrity()
        return try database.queue.read { db in
            let unified = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'job_postings')") ?? false
            let applicationSQL = unified
                ? "SELECT a.*, p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id ORDER BY a.id"
                : "SELECT * FROM applications ORDER BY id"
            let inboxSQL = unified
                ? "SELECT i.*, p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id ORDER BY i.id"
                : "SELECT * FROM inbox_items ORDER BY id"
            let applications = try Row.fetchAll(db, sql: applicationSQL).map(Self.application(from:))
            let events = try Row.fetchAll(db, sql: "SELECT * FROM events ORDER BY id").map(Self.event(from:))
            let inboxItems = try Row.fetchAll(db, sql: inboxSQL).map(Self.inboxItem(from:))
            let careerContext = try Self.careerContextIfAvailable(in: db)
            return JobProject(
                rootURL: projectRootURL,
                applications: applications,
                events: events,
                inboxItems: inboxItems,
                careerContext: careerContext
            )
        }
    }

    /// SQLite v1 does not contain Career Context. A read-only v1 project must
    /// remain loadable rather than failing because it cannot run v2 migration.
    private static func careerContextIfAvailable(in db: Database) throws -> CareerContextSnapshot? {
        let tableExists = try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'career_context')"
        ) ?? false
        return tableExists ? try SQLiteCareerContextRepository.snapshot(in: db) : nil
    }

    nonisolated static func application(from row: Row) throws -> JobApplication {
        JobApplication(
            schemaVersion: try value(row, "schema_version"),
            id: try value(row, "id"),
            postingOrigin: try value(row, "posting_origin"),
            posting: try posting(from: row),
            assessment: ApplicationAssessment(
                notes: row["notes"],
                matchScore: row.columnNames.contains("match_score") ? row["match_score"] : nil,
                scoreOrigin: row.columnNames.contains("score_origin") ? row["score_origin"] : nil,
                eligibility: row.columnNames.contains("eligibility") ? row["eligibility"] : nil,
                ratingPolicyVersion: row.columnNames.contains("rating_policy_version") ? row["rating_policy_version"] : nil
            ),
            tracking: ApplicationTracking(
                status: try value(row, "status"), stage: row["stage"], priority: try value(row, "priority"),
                appliedDate: row["applied_date"], lastUpdated: row["last_updated"],
                nextFollowUp: row["next_follow_up"], contactText: row["contact_text"], sourceText: row["source_text"]
            )
        )
    }

    nonisolated static func event(from row: Row) throws -> JobEvent {
        JobEvent(
            id: try value(row, "id"), applicationID: try value(row, "application_id"),
            date: try value(row, "date"), type: try value(row, "type"), detail: row["detail"], source: try value(row, "source")
        )
    }

    nonisolated static func inboxItem(from row: Row) throws -> JobInboxItem {
        let sourceValue: String = try value(row, "capture_source")
        let statusValue: String = try value(row, "collection_status")
        guard let source = InboxCaptureSource(rawValue: sourceValue),
              let status = InboxCollectionStatus(rawValue: statusValue) else {
            throw ProjectDatabaseError.invalidDatabase("Inbox 枚举字段无效")
        }
        return JobInboxItem(
            schemaVersion: try value(row, "schema_version"), id: try value(row, "id"),
            captureSource: source, capturedAt: try value(row, "captured_at"), collectionStatus: status,
            applicationID: row["application_id"], posting: try posting(from: row)
        )
    }

    nonisolated static func posting(from row: Row) throws -> ApplicationPosting {
        let json: String = try value(row, "posting_json")
        do {
            return try JSONDecoder().decode(ApplicationPosting.self, from: Data(json.utf8))
        } catch {
            throw ProjectDatabaseError.invalidDatabase("posting_json 无法解析：\(error.localizedDescription)")
        }
    }

    nonisolated static func value<T: DatabaseValueConvertible>(_ row: Row, _ column: String) throws -> T {
        guard let value: T = row[column] else {
            throw ProjectDatabaseError.invalidDatabase("列 \(column) 为 NULL 或类型不正确")
        }
        return value
    }
}
