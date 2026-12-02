import Foundation
import GRDB

enum JSONLProjectImportError: LocalizedError, Equatable {
    case duplicateID(String)
    case invalidRecord(String)
    case invalidRelationship(String)
    case rawPostingMissing(String)

    var errorDescription: String? {
        switch self {
        case let .duplicateID(id): "迁移源数据包含重复 ID：\(id)。"
        case let .invalidRecord(message): "迁移源数据无效：\(message)"
        case let .invalidRelationship(message): "迁移源数据关联无效：\(message)"
        case let .rawPostingMissing(id): "无法保留记录 \(id) 的原始 Posting JSON。"
        }
    }
}

/// Imports a JSONL project into a separately selected SQLite file. It never
/// writes to the source JSONL directory except for the caller-provided target
/// database path, which Phase 1 tests place in a disposable fixture copy.
struct JSONLProjectImporter {
    func `import`(projectRootURL: URL, databaseURL: URL, targetMigrationForTesting: String? = nil) throws -> ProjectDatabase {
        guard !FileManager.default.fileExists(atPath: databaseURL.path(percentEncoded: false)) else {
            throw ProjectDatabaseError.databaseAlreadyExists
        }

        // This preserves current project-layout validation and Codable checks.
        let project = try ProjectLoader().load(rootURL: projectRootURL)
        let rawApplications = try rawRecords(at: projectRootURL.appendingPathComponent("data/applications.jsonl"))
        let rawInbox = try rawRecordsIfPresent(at: projectRootURL.appendingPathComponent("data/inbox.jsonl"))
        try validate(project: project, rawApplications: rawApplications, rawInbox: rawInbox)

        let database = try ProjectDatabase(url: databaseURL, createIfMissing: true)
        do {
            // Import and validate the original JSONL values before the first writable
            // project open maps historical ratings and installs the v5 write guards.
            try DatabaseMigrations.makeMigrator().migrate(
                database.queue,
                upTo: targetMigrationForTesting ?? DatabaseMigrations.sharedPostings
            )
            try database.queue.write { db in
                // DatabaseQueue.write provides the transaction boundary. Avoid
                // nesting BEGIN IMMEDIATE inside it, while keeping all three
                // data sets committed or rolled back together.
                try insert(project.applications, rawRecords: rawApplications, into: db)
                try insert(project.events, into: db)
                try insert(project.inboxItems, rawRecords: rawInbox, into: db)
            }
            try database.checkIntegrity()
            return database
        } catch {
            try? database.close()
            throw error
        }
    }

    private func insert(_ applications: [JobApplication], rawRecords: [String: RawRecord], into db: Database) throws {
        let unified = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'job_postings')") ?? false
        for application in applications {
            let postingJSON = try postingJSON(for: application.id, rawRecords: rawRecords)
            let legacyRating = (rawRecords[application.id]?.object["assessment"] as? [String: Any])?["rating"]
            let postingID = "application:" + application.id
            if unified {
                try db.execute(sql: "INSERT INTO job_postings (id, posting_json) VALUES (?, ?)", arguments: [postingID, postingJSON])
            }
            let postingColumn = unified ? "posting_id" : "posting_json"
            try db.execute(
                sql: """
                    INSERT INTO applications (
                        id, schema_version, posting_origin, \(postingColumn), rating, notes,
                        status, stage, priority, applied_date, last_updated, next_follow_up,
                        contact_text, source_text
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    application.id, application.schemaVersion, application.postingOrigin, unified ? postingID : postingJSON,
                    legacyRating as? String, application.assessment.notes,
                    application.tracking.status, application.tracking.stage, application.tracking.priority,
                    application.tracking.appliedDate, application.tracking.lastUpdated,
                    application.tracking.nextFollowUp, application.tracking.contactText,
                    application.tracking.sourceText,
                ]
            )
        }
    }

    private func insert(_ events: [JobEvent], into db: Database) throws {
        for event in events {
            try db.execute(
                sql: "INSERT INTO events (id, application_id, date, type, detail, source) VALUES (?, ?, ?, ?, ?, ?)",
                arguments: [event.id, event.applicationID, event.date, event.type, event.detail, event.source]
            )
        }
    }

    private func insert(_ inboxItems: [JobInboxItem], rawRecords: [String: RawRecord], into db: Database) throws {
        let unified = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'job_postings')") ?? false
        for item in inboxItems.sorted(by: { $0.id < $1.id }) {
            let postingJSON = try postingJSON(for: item.id, rawRecords: rawRecords)
            let postingID: String
            if unified, let applicationID = item.applicationID {
                guard let row = try Row.fetchOne(db, sql: "SELECT p.id, p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id WHERE a.id = ?", arguments: [applicationID]) else {
                    throw JSONLProjectImportError.invalidRelationship("Inbox 关联 Application 不存在")
                }
                postingID = row["id"]
                let previous: String = row["posting_json"]
                let merged = try UnifiedPostingMerge.merge(primary: previous, secondary: postingJSON)
                _ = try JSONDecoder().decode(ApplicationPosting.self, from: Data(merged.postingJSON.utf8))
                try db.execute(sql: "UPDATE job_postings SET posting_json = ? WHERE id = ?", arguments: [merged.postingJSON, postingID])
                for conflict in merged.conflicts {
                    try db.execute(sql: "INSERT INTO posting_migration_conflicts (posting_id, inbox_id, field_path, primary_json, secondary_json) VALUES (?, ?, ?, ?, ?)", arguments: [postingID, item.id, conflict.path, conflict.primaryJSON, conflict.secondaryJSON])
                }
            } else {
                postingID = "inbox:" + item.id
                if unified { try db.execute(sql: "INSERT INTO job_postings (id, posting_json) VALUES (?, ?)", arguments: [postingID, postingJSON]) }
            }
            let postingColumn = unified ? "posting_id" : "posting_json"
            try db.execute(
                sql: """
                    INSERT INTO inbox_items (
                        id, schema_version, capture_source, captured_at, collection_status,
                        application_id, \(postingColumn)
                    ) VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    item.id, item.schemaVersion, item.captureSource.rawValue, item.capturedAt,
                    item.collectionStatus.rawValue, item.applicationID, unified ? postingID : postingJSON,
                ]
            )
        }
    }

    private func validate(project: JobProject, rawApplications: [String: RawRecord], rawInbox: [String: RawRecord]) throws {
        try validateUnique(project.applications.map(\.id), kind: "Application")
        try validateUnique(project.events.map(\.id), kind: "Event")
        try validateUnique(project.inboxItems.map(\.id), kind: "Inbox")
        guard project.applications.count == rawApplications.count else {
            throw JSONLProjectImportError.invalidRecord("Application JSONL 与解码结果数量不一致")
        }
        guard project.inboxItems.count == rawInbox.count else {
            throw JSONLProjectImportError.invalidRecord("Inbox JSONL 与解码结果数量不一致")
        }

        let applicationIDs = Set(project.applications.map(\.id))
        for application in project.applications {
            let legacyRating = (rawApplications[application.id]?.object["assessment"] as? [String: Any])?["rating"]
            guard legacyRating == nil || legacyRating is NSNull || legacyRating is String else {
                throw JSONLProjectImportError.invalidRecord("Application \(application.id) 的历史 rating 格式无效")
            }
            guard application.schemaVersion == "2.0",
                  application.id.matches("^app_[0-9]+$"),
                  !application.postingOrigin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ["applied", "active", "offer", "rejected", "paused", "withdrawn"].contains(application.tracking.status),
                  ["high", "medium", "low", "watch"].contains(application.tracking.priority) else {
                throw JSONLProjectImportError.invalidRecord("Application \(application.id) 不符合 Schema v2")
            }
            if let appliedDate = application.tracking.appliedDate, DateOnly.date(from: appliedDate) == nil {
                throw JSONLProjectImportError.invalidRecord("Application \(application.id) applied_date 无效")
            }
        }
        for event in project.events {
            guard event.id.matches("^evt_[0-9]+$"), applicationIDs.contains(event.applicationID),
                  DateOnly.date(from: event.date) != nil,
                  !event.type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !event.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw JSONLProjectImportError.invalidRelationship("Event \(event.id) 无法关联到有效 Application")
            }
        }
        for item in project.inboxItems {
            guard item.schemaVersion == "1.0", item.id.matches("^inbox_[0-9]+$") else {
                throw JSONLProjectImportError.invalidRecord("Inbox \(item.id) 不符合 Schema v1")
            }
            if let applicationID = item.applicationID, !applicationIDs.contains(applicationID) {
                throw JSONLProjectImportError.invalidRelationship("Inbox \(item.id) 指向不存在的 Application \(applicationID)")
            }
        }
    }

    private func validateUnique(_ ids: [String], kind: String) throws {
        guard Set(ids).count == ids.count else { throw JSONLProjectImportError.duplicateID(kind) }
    }

    private func postingJSON(for id: String, rawRecords: [String: RawRecord]) throws -> String {
        guard let record = rawRecords[id], let posting = record.object["posting"] else {
            throw JSONLProjectImportError.rawPostingMissing(id)
        }
        guard JSONSerialization.isValidJSONObject(posting),
              let data = try? JSONSerialization.data(withJSONObject: posting, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else {
            throw JSONLProjectImportError.rawPostingMissing(id)
        }
        return text
    }

    private func rawRecordsIfPresent(at url: URL) throws -> [String: RawRecord] {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return [:] }
        return try rawRecords(at: url)
    }

    private func rawRecords(at url: URL) throws -> [String: RawRecord] {
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw JSONLProjectImportError.invalidRecord("无法读取 \(url.lastPathComponent)")
        }
        var records: [String: RawRecord] = [:]
        for (index, rawLine) in text.split(whereSeparator: \.isNewline).enumerated() {
            let line = String(rawLine)
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = object["id"] as? String, !id.isEmpty else {
                throw JSONLProjectImportError.invalidRecord("\(url.lastPathComponent) 第 \(index + 1) 行不是有效对象")
            }
            guard records[id] == nil else { throw JSONLProjectImportError.duplicateID(id) }
            records[id] = RawRecord(object: object)
        }
        return records
    }

    private struct RawRecord {
        let object: [String: Any]
    }
}

private extension String {
    func matches(_ pattern: String) -> Bool {
        range(of: pattern, options: .regularExpression) != nil
    }
}
