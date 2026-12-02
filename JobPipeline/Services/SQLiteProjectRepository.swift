import Foundation
import GRDB

struct EventDeletionRequest: Codable, Hashable {
    let expectedProjectID: String
    let applicationID: String
    let eventID: String
    let expectedRevision: String
    let expectedEventRevision: String
    let idempotencyKey: String
    enum CodingKeys: String, CodingKey {
        case expectedProjectID = "expected_project_id", applicationID = "application_id", eventID = "event_id"
        case expectedRevision = "expected_revision", expectedEventRevision = "expected_event_revision", idempotencyKey = "idempotency_key"
    }
}
struct EventDeletionOutcome: Codable, Hashable {
    let applicationID: String
    let eventID: String
    let revision: String
    let idempotentReplay: Bool
    enum CodingKeys: String, CodingKey { case applicationID = "application_id", eventID = "event_id", revision, idempotentReplay = "idempotent_replay" }
}

struct ApplicationPostingReplacementRequest: Decodable {
    let expectedProjectID: String
    let applicationID: String
    let inboxID: String
    let expectedApplicationRevision: String
    let expectedInboxRevision: String

    enum CodingKeys: String, CodingKey {
        case expectedProjectID = "expected_project_id"
        case applicationID = "application_id"
        case inboxID = "inbox_id"
        case expectedApplicationRevision = "expected_application_revision"
        case expectedInboxRevision = "expected_inbox_revision"
    }
}

struct ApplicationPostingReplacementOutcome: Encodable {
    let applicationID: String
    let inboxID: String
    let postingID: String
    let applicationRevision: String
    let inboxRevision: String
    let idempotentReplay: Bool

    enum CodingKeys: String, CodingKey {
        case applicationID = "application_id"
        case inboxID = "inbox_id"
        case postingID = "posting_id"
        case applicationRevision = "application_revision"
        case inboxRevision = "inbox_revision"
        case idempotentReplay = "idempotent_replay"
    }
}

/// Business errors for SQLite project writes.
enum SQLiteProjectRepositoryError: LocalizedError, Equatable {
    case applicationNotFound(String)
    case inboxNotFound(String)
    case eventNotFound(String)
    case duplicateID(String)
    case duplicateApplication(String)
    case conversionConflict(String)
    case postingReplacementConflict(String)
    case staleApplication
    case staleInbox
    case invalidData(String)

    var errorDescription: String? {
        switch self {
        case let .applicationNotFound(id): "未找到 Application：\(id)"
        case let .inboxNotFound(id): "未找到 Inbox：\(id)"
        case let .eventNotFound(id): "未找到 Event：\(id)"
        case let .duplicateID(id): "ID 已存在：\(id)"
        case let .duplicateApplication(id): "相同岗位已存在：\(id)"
        case let .conversionConflict(message): "Inbox 已转换，但本次请求与已保存结果冲突：\(message)"
        case let .postingReplacementConflict(message): message
        case .staleApplication: "Application 在更新前已被修改。"
        case .staleInbox: "Inbox 在更新前已被修改。"
        case let .invalidData(message): "SQLite Repository 数据无效：\(message)"
        }
    }
}

struct SQLiteApplicationCreateRequest {
    let postingOrigin: String
    let posting: ApplicationPosting
    /// When supplied, this is preserved byte-for-byte as the authoritative
    /// posting payload. It is required by callers that need unknown fields.
    let rawPostingJSON: String?
    let assessment: ApplicationAssessment
    let tracking: ApplicationTracking
    let event: ApplicationCreationEvent?
    /// Intended for deterministic fixture tests and migration recovery only.
    let requestedID: String?
    let requestedEventID: String?

    init(
        postingOrigin: String,
        posting: ApplicationPosting,
        rawPostingJSON: String? = nil,
        assessment: ApplicationAssessment,
        tracking: ApplicationTracking,
        event: ApplicationCreationEvent? = nil,
        requestedID: String? = nil,
        requestedEventID: String? = nil
    ) {
        self.postingOrigin = postingOrigin
        self.posting = posting
        self.rawPostingJSON = rawPostingJSON
        self.assessment = assessment
        self.tracking = tracking
        self.event = event
        self.requestedID = requestedID
        self.requestedEventID = requestedEventID
    }
}

struct SQLiteApplicationCreateOutcome: Hashable {
    let created: Bool
    let applicationID: String
    let eventID: String?
    let similarApplicationIDs: [String]
}

struct SQLiteInboxCreateRequest {
    let captureSource: InboxCaptureSource
    let capturedAt: String
    let collectionStatus: InboxCollectionStatus
    let applicationID: String?
    let posting: ApplicationPosting
    let rawPostingJSON: String?
    let requestedID: String?

    init(
        captureSource: InboxCaptureSource,
        capturedAt: String,
        collectionStatus: InboxCollectionStatus,
        applicationID: String? = nil,
        posting: ApplicationPosting,
        rawPostingJSON: String? = nil,
        requestedID: String? = nil
    ) {
        self.captureSource = captureSource
        self.capturedAt = capturedAt
        self.collectionStatus = collectionStatus
        self.applicationID = applicationID
        self.posting = posting
        self.rawPostingJSON = rawPostingJSON
        self.requestedID = requestedID
    }
}

struct SQLiteInboxCreateOutcome: Hashable {
    let created: Bool
    let inboxID: String
    let similarInboxIDs: [String]
    var enrichedFields: [String] = []
    var conflictingFields: [String] = []
    var didMutate: Bool { created || !enrichedFields.isEmpty }
}

/// One explicitly selected Inbox record in an all-or-nothing bulk deletion.
/// Revisions are required so a stale MCP selection cannot remove a record
/// that has changed since it was reviewed.
struct SQLiteInboxDeletionItem: Codable, Hashable {
    let inboxID: String
    let expectedRevision: String

    enum CodingKeys: String, CodingKey {
        case inboxID = "inbox_id"
        case expectedRevision = "expected_revision"
    }
}

struct SQLiteInboxBulkDeletionOutcome: Codable, Hashable {
    let deletedInboxIDs: [String]
    let deletedCount: Int

    enum CodingKeys: String, CodingKey {
        case deletedInboxIDs = "deleted_inbox_ids"
        case deletedCount = "deleted_count"
    }
}

/// MCP-facing request. ProjectStore validates the project identity before the
/// database-only repository sees the selected Inbox rows.
struct InboxBulkDeletionRequest: Codable, Hashable {
    let expectedProjectID: String
    let items: [SQLiteInboxDeletionItem]

    enum CodingKeys: String, CodingKey {
        case expectedProjectID = "expected_project_id"
        case items
    }
}

struct InboxStatusUpdateItem: Codable, Hashable {
    let inboxID: String
    let expectedRevision: String
    let collectionStatus: InboxCollectionStatus
    enum CodingKeys: String, CodingKey {
        case inboxID = "inbox_id", expectedRevision = "expected_revision", collectionStatus = "collection_status"
    }
}
struct InboxStatusUpdateRequest: Codable, Hashable {
    let expectedProjectID: String
    let items: [InboxStatusUpdateItem]
    enum CodingKeys: String, CodingKey { case expectedProjectID = "expected_project_id", items }
}
struct InboxStatusUpdateOutcome: Codable, Hashable {
    struct Item: Codable, Hashable {
        let inboxID: String
        let revision: String
        enum CodingKeys: String, CodingKey { case inboxID = "inbox_id", revision }
    }
    let updatedCount: Int
    let unchangedCount: Int
    let items: [Item]
    enum CodingKeys: String, CodingKey { case updatedCount = "updated_count", unchangedCount = "unchanged_count", items }
}

/// Conversion is intentionally narrow: an Inbox item can only become an
/// Application after the user has actually applied. The caller supplies the
/// human assessment and tracking fields; the captured Posting is never
/// regenerated by this request.
struct SQLiteInboxConversionRequest: Codable, Hashable {
    let inboxID: String
    let expectedInboxRevision: String
    let assessment: ApplicationAssessment
    let tracking: ApplicationTracking
    let event: ApplicationCreationEvent
}

enum SQLiteInboxConversionStatus: String, Codable, Hashable {
    case created
    case alreadyConverted = "already_converted"
    case possibleDuplicate = "possible_duplicate"
}

struct SQLiteInboxConversionOutcome: Codable, Hashable {
    let status: SQLiteInboxConversionStatus
    let inboxID: String
    /// Nil for `possible_duplicate`: the existing Application must never be
    /// silently associated with this Inbox item.
    let applicationID: String?
    let eventID: String?
    let possibleDuplicateApplicationID: String?

    enum CodingKeys: String, CodingKey {
        case status
        case inboxID = "inbox_id"
        case applicationID = "application_id"
        case eventID = "event_id"
        case possibleDuplicateApplicationID = "possible_duplicate_application_id"
    }
}

/// MCP-facing conversion request. The project ID is checked by ProjectStore;
/// the repository intentionally remains path-free and database-only.
struct InboxApplicationConversionRequest: Codable, Hashable {
    let inboxID: String
    let expectedInboxRevision: String?
    let expectedProjectID: String?
    let assessment: ApplicationAssessment
    let tracking: ApplicationCreationTracking
    let event: ApplicationCreationEvent

    enum CodingKeys: String, CodingKey {
        case inboxID = "inbox_id"
        case expectedInboxRevision = "expected_inbox_revision"
        case expectedProjectID = "expected_project_id"
        case assessment, tracking, event
    }

    func repositoryRequest() throws -> SQLiteInboxConversionRequest {
        guard let expectedInboxRevision, !expectedInboxRevision.isEmpty else {
            throw SQLiteProjectRepositoryError.invalidData("expected_inbox_revision 为 SQLite Inbox 转换必填项")
        }
        return SQLiteInboxConversionRequest(
            inboxID: inboxID,
            expectedInboxRevision: expectedInboxRevision,
            assessment: assessment,
            tracking: ApplicationTracking(
                status: tracking.status, stage: tracking.stage, priority: tracking.priority,
                appliedDate: tracking.appliedDate, lastUpdated: nil,
                nextFollowUp: tracking.nextFollowUp, contactText: tracking.contactText,
                sourceText: tracking.sourceText
            ),
            event: event
        )
    }
}

/// The one concrete SQLite repository for Phase 2A. Each mutating public
/// method enters DatabaseQueue.write, which is GRDB's transaction boundary.
final class SQLiteProjectRepository {
    private let database: ProjectDatabase
    private let now: () -> Date

    init(database: ProjectDatabase, now: @escaping () -> Date = Date.init) {
        self.database = database
        self.now = now
    }

    // MARK: Applications

    func application(id: String) throws -> JobApplication {
        try database.queue.read { db in
            guard let row = try Row.fetchOne(db, sql: applicationSelect(db) + " WHERE a.id = ?", arguments: [id]) else {
                throw SQLiteProjectRepositoryError.applicationNotFound(id)
            }
            return try SQLiteProjectLoader.application(from: row)
        }
    }

    func createApplication(_ request: SQLiteApplicationCreateRequest) throws -> SQLiteApplicationCreateOutcome {
        try database.queue.write { db in
            let existingRows = try Row.fetchAll(db, sql: applicationSelect(db) + " ORDER BY a.id")
            let existing = try existingRows.map(SQLiteProjectLoader.application(from:))
            let similarIDs = similarApplicationIDs(for: request.posting, in: existing)
            if let duplicate = exactDuplicateApplicationID(for: request.posting, in: existing) {
                return SQLiteApplicationCreateOutcome(created: false, applicationID: duplicate, eventID: nil, similarApplicationIDs: similarIDs)
            }

            let applicationID = try allocatedID(request.requestedID, prefix: "app_", from: existing.map(\.id))
            let postingJSON = try authoritativePostingJSON(posting: request.posting, rawPostingJSON: request.rawPostingJSON)
            let tracking = ApplicationTracking(
                status: request.tracking.status,
                stage: request.tracking.stage,
                priority: request.tracking.priority,
                appliedDate: request.tracking.appliedDate,
                lastUpdated: DateOnly.string(from: now()),
                nextFollowUp: request.tracking.nextFollowUp,
                contactText: request.tracking.contactText,
                sourceText: request.tracking.sourceText
            )
            let application = JobApplication(
                schemaVersion: "2.0",
                id: applicationID,
                postingOrigin: request.postingOrigin,
                posting: request.posting,
                assessment: request.assessment,
                tracking: tracking
            )
            try validate(application: application)
            if tracking.appliedDate != nil, request.event == nil {
                throw SQLiteProjectRepositoryError.invalidData("首次记录投递日期时必须同时创建对应 Event")
            }

            try insert(application: application, postingJSON: postingJSON, into: db)
            var eventID: String?
            if let eventInput = request.event {
                let existingEventIDs = try String.fetchAll(db, sql: "SELECT id FROM events")
                let allocatedEventID = try allocatedID(request.requestedEventID, prefix: "evt_", from: existingEventIDs)
                let event = JobEvent(id: allocatedEventID, applicationID: applicationID, date: eventInput.date, type: eventInput.type, detail: eventInput.detail, source: eventInput.source)
                try validate(event: event)
                try insert(event: event, into: db)
                eventID = allocatedEventID
            }
            return SQLiteApplicationCreateOutcome(created: true, applicationID: applicationID, eventID: eventID, similarApplicationIDs: similarIDs)
        }
    }

    /// Updates the percentage score and its metadata.
    func updateMatchScore(applicationID: String, score: Int?, origin: String?, eligibility: String?, policyVersion: Int?, expectedRevision: String?) throws -> JobApplication {
        try database.queue.write { db in
            guard try db.columns(in: "applications").contains(where: { $0.name == "match_score" }) else {
                throw SQLiteProjectRepositoryError.invalidData("评分数据库尚未升级至 v5")
            }
            guard expectedRevision != nil else { throw SQLiteProjectRepositoryError.invalidData("必须提供 expected_revision") }
            let current = try requiredApplication(id: applicationID, db: db)
            try requireApplicationRevision(current, expectedRevision: expectedRevision)
            guard score.map({ (0...100).contains($0) }) ?? true,
                  origin.map({ ["legacy_mapped", "evaluated"].contains($0) }) ?? true,
                  eligibility.map({ ["eligible", "needs_verification", "excluded"].contains($0) }) ?? true,
                  policyVersion.map({ $0 > 0 }) ?? true,
                  (score == nil) == (origin == nil) else {
                throw SQLiteProjectRepositoryError.invalidData("评分或来源无效")
            }
            try db.execute(sql: "UPDATE applications SET match_score = ?, score_origin = ?, eligibility = ?, rating_policy_version = ? WHERE id = ?", arguments: [score, origin, eligibility, policyVersion, applicationID])
            return try requiredApplication(id: applicationID, db: db)
        }
    }

    func updateAssessment(applicationID: String, assessment: ApplicationAssessment, expectedRevision: String?) throws -> JobApplication {
        try database.queue.write { db in
            let current = try requiredApplication(id: applicationID, db: db)
            try requireApplicationRevision(current, expectedRevision: expectedRevision)
            if assessment.matchScore != nil || assessment.scoreOrigin != nil || assessment.eligibility != nil || assessment.ratingPolicyVersion != nil {
                throw SQLiteProjectRepositoryError.invalidData("请使用 updateMatchScore 修改评分字段")
            }
            let updated = JobApplication(
                schemaVersion: current.schemaVersion, id: current.id, postingOrigin: current.postingOrigin, posting: current.posting,
                assessment: assessment,
                tracking: trackingWithCurrentTimestamp(current.tracking)
            )
            try validate(application: updated)
            try db.execute(sql: "UPDATE applications SET notes = ?, last_updated = ? WHERE id = ?", arguments: [assessment.notes, updated.tracking.lastUpdated, applicationID])
            return try requiredApplication(id: applicationID, db: db)
        }
    }

    func updateTracking(applicationID: String, tracking: ApplicationTracking, expectedRevision: String?) throws -> JobApplication {
        try database.queue.write { db in
            let current = try requiredApplication(id: applicationID, db: db)
            try requireApplicationRevision(current, expectedRevision: expectedRevision)
            if current.tracking.appliedDate != nil, current.tracking.appliedDate != tracking.appliedDate {
                throw SQLiteProjectRepositoryError.invalidData("tracking.applied_date 已存在，不能覆盖原始投递日期")
            }
            let updatedTracking = ApplicationTracking(
                status: tracking.status, stage: tracking.stage, priority: tracking.priority,
                appliedDate: tracking.appliedDate, lastUpdated: DateOnly.string(from: now()),
                nextFollowUp: tracking.nextFollowUp, contactText: tracking.contactText, sourceText: tracking.sourceText
            )
            let updated = JobApplication(
                schemaVersion: current.schemaVersion, id: current.id, postingOrigin: current.postingOrigin,
                posting: current.posting, assessment: current.assessment, tracking: updatedTracking
            )
            try validate(application: updated)
            try db.execute(sql: """
                UPDATE applications SET status = ?, stage = ?, priority = ?, applied_date = ?, last_updated = ?,
                    next_follow_up = ?, contact_text = ?, source_text = ? WHERE id = ?
                """, arguments: [
                    updatedTracking.status, updatedTracking.stage, updatedTracking.priority, updatedTracking.appliedDate,
                    updatedTracking.lastUpdated, updatedTracking.nextFollowUp, updatedTracking.contactText,
                    updatedTracking.sourceText, applicationID,
                ])
            return updated
        }
    }

    /// SQLite equivalent of ProjectWriter.update. Posting modifications edit
    /// only the requested path inside the authoritative raw JSON object, so
    /// unknown future Posting fields survive unchanged.
    func update(request: ApplicationUpdateRequest) throws -> ApplicationUpdateOutcome {
        try database.queue.write { db in
            let record = try requiredApplicationRecord(id: request.applicationID, db: db)
            let current = record.application
            if request.operations.contains(where: { ["assessment.match_score", "assessment.score_origin", "assessment.eligibility", "assessment.rating_policy_version"].contains($0.path) }), request.expectedRevision == nil {
                throw SQLiteProjectRepositoryError.invalidData("评分更新必须提供 expected_revision")
            }
            try requireApplicationRevision(current, expectedRevision: request.expectedRevision)
            guard ["fill_missing", "replace_provided"].contains(request.postingMode) else {
                throw SQLiteProjectRepositoryError.invalidData("posting_mode 无效")
            }

            var rawPosting = try postingObject(from: record.postingJSON)
            var assessment = current.assessment
            var tracking = current.tracking
            var changed: [String] = []
            var postingChanged = false
            var scoreChanged = false
            var requiresAppliedEvent = false

            for operation in request.operations {
                guard allowedUpdatePaths.contains(operation.path) else {
                    throw SQLiteProjectRepositoryError.invalidData("不允许更新字段：\(operation.path)")
                }
                let newValue = jsonValue(for: operation.value)
                if operation.path.hasPrefix("posting.") {
                    let components = operation.path.split(separator: ".").map(String.init)
                    let oldValue = jsonValue(at: Array(components.dropFirst()), in: rawPosting)
                    if request.postingMode == "fill_missing", !isNullJSON(oldValue) { continue }
                    if request.postingMode == "replace_provided", operation.path == "posting.job.title" || operation.path == "posting.company.name",
                       let old = stringJSON(oldValue), let new = stringJSON(newValue), normalizedText(old) != normalizedText(new) {
                        throw SQLiteProjectRepositoryError.invalidData("posting_conflict: 岗位或公司与现有记录不一致")
                    }
                    if !equalJSON(oldValue, newValue) {
                        setJSON(newValue, at: Array(components.dropFirst()), in: &rawPosting)
                        postingChanged = true
                        changed.append(operation.path)
                    }
                    continue
                }

                let didChange: Bool
                switch operation.path {
                case "assessment.match_score", "assessment.rating_policy_version":
                    guard try db.columns(in: "applications").contains(where: { $0.name == "match_score" }) else { throw SQLiteProjectRepositoryError.invalidData("migration_required: 评分数据库尚未升级至 v5") }
                    let value: Int?
                    switch operation.value { case let .integer(number): value = number; case .null: value = nil; default: throw SQLiteProjectRepositoryError.invalidData("评分必须为整数或 null") }
                    if operation.path == "assessment.match_score" {
                        guard value.map({ (0...100).contains($0) }) ?? true else { throw SQLiteProjectRepositoryError.invalidData("match_score 必须在 0–100") }
                        didChange = assessment.matchScore != value; assessment.matchScore = value
                    } else {
                        guard value.map({ $0 > 0 }) ?? true else { throw SQLiteProjectRepositoryError.invalidData("rating_policy_version 无效") }
                        didChange = assessment.ratingPolicyVersion != value; assessment.ratingPolicyVersion = value
                    }
                    scoreChanged = scoreChanged || didChange
                case "assessment.score_origin", "assessment.eligibility":
                    guard try db.columns(in: "applications").contains(where: { $0.name == "match_score" }) else { throw SQLiteProjectRepositoryError.invalidData("migration_required: 评分数据库尚未升级至 v5") }
                    let value = optionalStringJSON(newValue)
                    guard operation.value == .null || value != nil else { throw SQLiteProjectRepositoryError.invalidData("评分字段类型无效") }
                    if operation.path == "assessment.score_origin" {
                        guard value.map({ ["legacy_mapped", "evaluated"].contains($0) }) ?? true else { throw SQLiteProjectRepositoryError.invalidData("score_origin 无效") }
                        didChange = assessment.scoreOrigin != value; assessment.scoreOrigin = value
                    } else {
                        guard value.map({ ["eligible", "needs_verification", "excluded"].contains($0) }) ?? true else { throw SQLiteProjectRepositoryError.invalidData("eligibility 无效") }
                        didChange = assessment.eligibility != value; assessment.eligibility = value
                    }
                    scoreChanged = scoreChanged || didChange
                case "assessment.notes":
                    let value = optionalStringJSON(newValue)
                    didChange = assessment.notes != value
                    assessment.notes = value
                case "tracking.status":
                    guard let value = stringJSON(newValue) else { throw SQLiteProjectRepositoryError.invalidData("tracking.status 必须为字符串") }
                    didChange = tracking.status != value
                    tracking = replacing(tracking, status: value)
                case "tracking.stage":
                    let value = optionalStringJSON(newValue)
                    didChange = tracking.stage != value
                    tracking = replacing(tracking, stage: value)
                case "tracking.priority":
                    guard let value = stringJSON(newValue) else { throw SQLiteProjectRepositoryError.invalidData("tracking.priority 必须为字符串") }
                    didChange = tracking.priority != value
                    tracking = replacing(tracking, priority: value)
                case "tracking.applied_date":
                    let value = optionalStringJSON(newValue)
                    if current.tracking.appliedDate != nil, current.tracking.appliedDate != value {
                        throw SQLiteProjectRepositoryError.invalidData("tracking.applied_date 已存在，不能通过 MCP 更新覆盖原始投递日期")
                    }
                    didChange = tracking.appliedDate != value
                    if didChange, current.tracking.appliedDate == nil, value != nil { requiresAppliedEvent = true }
                    tracking = replacing(tracking, appliedDate: value)
                case "tracking.next_follow_up":
                    let value = optionalStringJSON(newValue)
                    didChange = tracking.nextFollowUp != value
                    tracking = replacing(tracking, nextFollowUp: value)
                case "tracking.contact_text":
                    let value = optionalStringJSON(newValue)
                    didChange = tracking.contactText != value
                    tracking = replacing(tracking, contactText: value)
                case "tracking.source_text":
                    let value = optionalStringJSON(newValue)
                    didChange = tracking.sourceText != value
                    tracking = replacing(tracking, sourceText: value)
                default:
                    throw SQLiteProjectRepositoryError.invalidData("不允许更新字段：\(operation.path)")
                }
                if didChange { changed.append(operation.path) }
            }

            if requiresAppliedEvent, request.event == nil {
                throw SQLiteProjectRepositoryError.invalidData("首次记录投递日期时必须同时追加对应 Event")
            }
            guard !changed.isEmpty || request.event != nil else {
                return ApplicationUpdateOutcome(updated: false, applicationID: current.id, changedFields: [], eventID: nil, status: current.tracking.status)
            }

            let postingJSON: String
            let posting: ApplicationPosting
            if postingChanged {
                postingJSON = try String(decoding: JSONSerialization.data(withJSONObject: rawPosting, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
                posting = try decodePosting(postingJSON)
            } else {
                postingJSON = record.postingJSON
                posting = current.posting
            }
            if !changed.isEmpty {
                tracking = replacing(tracking, lastUpdated: DateOnly.string(from: now()))
            }
            let updated = JobApplication(
                schemaVersion: current.schemaVersion, id: current.id, postingOrigin: current.postingOrigin,
                posting: posting, assessment: assessment, tracking: tracking
            )
            try validate(application: updated)
            if try hasUnifiedPostings(db) {
                if postingChanged {
                    try db.execute(sql: "UPDATE job_postings SET posting_json = ? WHERE id = (SELECT posting_id FROM applications WHERE id = ?)", arguments: [postingJSON, current.id])
                    guard db.changesCount == 1 else { throw SQLiteProjectRepositoryError.applicationNotFound(current.id) }
                }
                try db.execute(sql: """
                    UPDATE applications SET notes = ?, status = ?, stage = ?, priority = ?,
                        applied_date = ?, last_updated = ?, next_follow_up = ?, contact_text = ?, source_text = ? WHERE id = ?
                    """, arguments: [assessment.notes, tracking.status, tracking.stage, tracking.priority,
                                      tracking.appliedDate, tracking.lastUpdated, tracking.nextFollowUp, tracking.contactText, tracking.sourceText, current.id])
            } else {
                try db.execute(sql: """
                    UPDATE applications SET posting_json = ?, notes = ?, status = ?, stage = ?, priority = ?,
                        applied_date = ?, last_updated = ?, next_follow_up = ?, contact_text = ?, source_text = ? WHERE id = ?
                    """, arguments: [postingJSON, assessment.notes, tracking.status, tracking.stage, tracking.priority,
                                      tracking.appliedDate, tracking.lastUpdated, tracking.nextFollowUp, tracking.contactText, tracking.sourceText, current.id])
            }

            if scoreChanged {
                guard (assessment.matchScore == nil) == (assessment.scoreOrigin == nil) else { throw SQLiteProjectRepositoryError.invalidData("match_score 与 score_origin 必须同时有值或同时为空") }
                try db.execute(sql: "UPDATE applications SET match_score = ?, score_origin = ?, eligibility = ?, rating_policy_version = ? WHERE id = ?", arguments: [assessment.matchScore, assessment.scoreOrigin, assessment.eligibility, assessment.ratingPolicyVersion, current.id])
            }
            var eventID: String?
            if let input = request.event {
                let allocatedEventID = try allocatedID(nil, prefix: "evt_", from: try String.fetchAll(db, sql: "SELECT id FROM events"))
                let event = JobEvent(id: allocatedEventID, applicationID: current.id, date: input.date, type: input.type, detail: input.detail, source: input.source)
                try validate(event: event)
                try insert(event: event, into: db)
                eventID = allocatedEventID
            }
            return ApplicationUpdateOutcome(updated: true, applicationID: current.id, changedFields: changed, eventID: eventID, status: tracking.status)
        }
    }

    /// Mirrors the native Application editor's save boundary: assessment and
    /// tracking changes, requested Event deletions, and the audit Event are
    /// committed together. `posting_json` is deliberately never updated.
    func save(draft: ApplicationDraft, deletingEventIDs: Set<JobEvent.ID> = []) throws -> JobApplication {
        try database.queue.write { db in
            let current = try requiredApplication(id: draft.applicationID, db: db)
            guard current.tracking.lastUpdated == draft.originalLastUpdated,
                  current.posting == draft.posting,
                  current.assessment == draft.originalAssessment else {
                throw SQLiteProjectRepositoryError.staleApplication
            }
            let changes = draft.changes
            guard !changes.isEmpty || !deletingEventIDs.isEmpty else { return current }

            let existingEventIDs = Set(try String.fetchAll(
                db,
                sql: "SELECT id FROM events WHERE application_id = ?",
                arguments: [current.id]
            ))
            guard deletingEventIDs.isSubset(of: existingEventIDs) else {
                throw SQLiteProjectRepositoryError.eventNotFound("待删除事件已不存在或不属于当前 Application")
            }

            if !deletingEventIDs.isEmpty {
                let placeholders = Array(repeating: "?", count: deletingEventIDs.count).joined(separator: ",")
                try db.execute(
                    sql: "DELETE FROM events WHERE application_id = ? AND id IN (\(placeholders))",
                    arguments: StatementArguments([current.id] + deletingEventIDs.sorted())
                )
                guard db.changesCount == deletingEventIDs.count else {
                    throw SQLiteProjectRepositoryError.eventNotFound("待删除事件已被修改")
                }
            }

            guard !changes.isEmpty else { return current }
            if case let .changed(rawScore) = changes.matchScore {
                guard try db.columns(in: "applications").contains(where: { $0.name == "match_score" }) else {
                    throw SQLiteProjectRepositoryError.invalidData("评分数据库尚未升级至 v5")
                }
                let score: Int?
                if let rawScore {
                    guard let parsed = Int(rawScore), (0...100).contains(parsed), String(parsed) == rawScore else { throw SQLiteProjectRepositoryError.invalidData("评分必须为 0–100 的整数") }
                    score = parsed
                } else { score = nil }
                try db.execute(sql: "UPDATE applications SET match_score = ?, score_origin = ?, rating_policy_version = NULL WHERE id = ?", arguments: [score, score == nil ? nil : "evaluated", current.id])
            }
            guard changes.hasOtherChanges else { return try requiredApplication(id: current.id, db: db) }
            let assessment = updatedAssessment(current.assessment, changes: changes)
            let tracking = updatedTracking(current.tracking, changes: changes)
            let updated = JobApplication(
                schemaVersion: current.schemaVersion,
                id: current.id,
                postingOrigin: current.postingOrigin,
                posting: current.posting,
                assessment: assessment,
                tracking: tracking
            )
            try validate(application: updated)
            try db.execute(sql: """
                UPDATE applications SET notes = ?, status = ?, stage = ?, priority = ?,
                    applied_date = ?, last_updated = ?, next_follow_up = ?, contact_text = ?, source_text = ?
                WHERE id = ?
                """, arguments: [
                    assessment.notes, tracking.status, tracking.stage, tracking.priority,
                    tracking.appliedDate, tracking.lastUpdated, tracking.nextFollowUp,
                    tracking.contactText, tracking.sourceText, current.id,
                ])
            let eventID = try allocatedID(nil, prefix: "evt_", from: try String.fetchAll(db, sql: "SELECT id FROM events"))
            let event = JobEvent(
                id: eventID,
                applicationID: current.id,
                date: DateOnly.string(from: now()),
                type: "application_updated",
                detail: updateDetail(changes: changes),
                source: "native_app"
            )
            try insert(event: event, into: db)
            return try requiredApplication(id: current.id, db: db)
        }
    }

    // MARK: Events

    func events(applicationID: String) throws -> [JobEvent] {
        try database.queue.read { db in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM applications WHERE id = ?)", arguments: [applicationID]) == true else {
                throw SQLiteProjectRepositoryError.applicationNotFound(applicationID)
            }
            return try Row.fetchAll(db, sql: "SELECT * FROM events WHERE application_id = ? ORDER BY date DESC, id DESC", arguments: [applicationID])
                .map(SQLiteProjectLoader.event(from:))
        }
    }

    func createEvent(applicationID: String, date: String, type: String, detail: String?, source: String, requestedID: String? = nil) throws -> JobEvent {
        try database.queue.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM applications WHERE id = ?)", arguments: [applicationID]) == true else {
                throw SQLiteProjectRepositoryError.applicationNotFound(applicationID)
            }
            let eventID = try allocatedID(requestedID, prefix: "evt_", from: try String.fetchAll(db, sql: "SELECT id FROM events"))
            let event = JobEvent(id: eventID, applicationID: applicationID, date: date, type: type, detail: detail, source: source)
            try validate(event: event)
            try insert(event: event, into: db)
            return event
        }
    }

    func deleteEvent(id: String) throws {
        try database.queue.write { db in
            try db.execute(sql: "DELETE FROM events WHERE id = ?", arguments: [id])
            guard db.changesCount > 0 else { throw SQLiteProjectRepositoryError.eventNotFound(id) }
        }
    }

    func deleteApplicationEvent(_ request: EventDeletionRequest) throws -> EventDeletionOutcome {
        guard !request.idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !request.expectedRevision.isEmpty, !request.expectedEventRevision.isEmpty else {
            throw SQLiteProjectRepositoryError.invalidData("缺少版本或幂等键")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let requestJSON = String(decoding: try encoder.encode(request), as: UTF8.self)
        return try database.queue.write { db in
            if let row = try Row.fetchOne(db, sql: "SELECT request_json, outcome_json FROM event_deletion_requests WHERE idempotency_key = ?", arguments: [request.idempotencyKey]) {
                let previous: String = row["request_json"]
                guard previous == requestJSON else { throw SQLiteProjectRepositoryError.invalidData("idempotency_conflict") }
                let json: String = row["outcome_json"]
                let outcome = try JSONDecoder().decode(EventDeletionOutcome.self, from: Data(json.utf8))
                return EventDeletionOutcome(applicationID: outcome.applicationID, eventID: outcome.eventID, revision: outcome.revision, idempotentReplay: true)
            }
            let application = try requiredApplication(id: request.applicationID, db: db)
            try requireApplicationRevision(application, expectedRevision: request.expectedRevision)
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM events WHERE id = ?", arguments: [request.eventID]) else { throw SQLiteProjectRepositoryError.eventNotFound(request.eventID) }
            let event = try SQLiteProjectLoader.event(from: row)
            guard event.applicationID == request.applicationID else { throw SQLiteProjectRepositoryError.invalidData("event_application_mismatch") }
            guard EventRevision.value(for: event) == request.expectedEventRevision else { throw SQLiteProjectRepositoryError.invalidData("event_revision_conflict") }
            try db.execute(sql: "DELETE FROM events WHERE id = ? AND application_id = ?", arguments: [request.eventID, request.applicationID])
            guard db.changesCount == 1 else { throw SQLiteProjectRepositoryError.eventNotFound(request.eventID) }
            let outcome = EventDeletionOutcome(applicationID: request.applicationID, eventID: request.eventID, revision: ApplicationRevision.value(for: application), idempotentReplay: false)
            try db.execute(sql: "INSERT INTO event_deletion_requests (idempotency_key, request_json, outcome_json) VALUES (?, ?, ?)", arguments: [request.idempotencyKey, requestJSON, String(decoding: try encoder.encode(outcome), as: UTF8.self)])
            return outcome
        }
    }

    // MARK: Inbox

    func inboxItem(id: String) throws -> JobInboxItem {
        try database.queue.read { db in
            guard let row = try Row.fetchOne(db, sql: inboxSelect(db) + " WHERE i.id = ?", arguments: [id]) else {
                throw SQLiteProjectRepositoryError.inboxNotFound(id)
            }
            return try SQLiteProjectLoader.inboxItem(from: row)
        }
    }

    func createInbox(_ request: SQLiteInboxCreateRequest) throws -> SQLiteInboxCreateOutcome {
        try database.queue.write { db in
            try validateInboxLink(request.applicationID, db: db)
            guard parseISO8601(request.capturedAt) != nil else {
                throw SQLiteProjectRepositoryError.invalidData("captured_at 无效")
            }
            let existing = try Row.fetchAll(db, sql: inboxSelect(db) + " ORDER BY i.id").map(SQLiteProjectLoader.inboxItem(from:))
            let similarIDs = similarInboxIDs(for: request.posting, in: existing)
            let normalizedURL = normalizedInboxURL(request.posting.metadata.sourceURL)
            let duplicates = existing.filter { normalizedURL != nil && normalizedInboxURL($0.posting.metadata.sourceURL) == normalizedURL }
            if !duplicates.isEmpty {
                guard duplicates.count == 1, let duplicate = duplicates.first else {
                    return SQLiteInboxCreateOutcome(created: false, inboxID: duplicates[0].id, similarInboxIDs: similarIDs, conflictingFields: ["identity.ambiguous"])
                }
                guard let row = try Row.fetchOne(db, sql: inboxSelect(db) + " WHERE i.id = ?", arguments: [duplicate.id]), let raw: String = row["posting_json"] else { throw SQLiteProjectRepositoryError.inboxNotFound(duplicate.id) }
                let merge = try enrichInboxPosting(raw: raw, incoming: request.posting)
                if let json = merge.json {
                    let sql = try hasUnifiedPostings(db)
                        ? "UPDATE job_postings SET posting_json = ? WHERE id = (SELECT posting_id FROM inbox_items WHERE id = ?)"
                        : "UPDATE inbox_items SET posting_json = ? WHERE id = ?"
                    try db.execute(sql: sql, arguments: [json, duplicate.id])
                    guard db.changesCount == 1 else { throw SQLiteProjectRepositoryError.staleInbox }
                }
                return SQLiteInboxCreateOutcome(created: false, inboxID: duplicate.id, similarInboxIDs: similarIDs, enrichedFields: merge.enriched, conflictingFields: merge.conflicts)
            }
            let inboxID = try allocatedID(request.requestedID, prefix: "inbox_", from: existing.map(\.id))
            let postingJSON = try authoritativePostingJSON(posting: request.posting, rawPostingJSON: request.rawPostingJSON)
            let item = JobInboxItem(
                schemaVersion: "1.0", id: inboxID, captureSource: request.captureSource,
                capturedAt: request.capturedAt, collectionStatus: request.collectionStatus,
                applicationID: request.applicationID, posting: request.posting
            )
            try validate(inbox: item)
            try insert(inbox: item, postingJSON: postingJSON, into: db)
            return SQLiteInboxCreateOutcome(created: true, inboxID: inboxID, similarInboxIDs: similarIDs)
        }
    }

    private func enrichInboxPosting(raw: String, incoming: ApplicationPosting) throws -> (json: String?, enriched: [String], conflicts: [String]) {
        var original = try postingObject(from: raw)
        let encoder = JSONEncoder()
        let candidate = try postingObject(from: String(decoding: try encoder.encode(incoming), as: UTF8.self))
        let fields: [String: [String]] = [
            "job": ["title", "salary_text", "location_text", "experience_text", "education_text", "description", "page_tags"],
            "company": ["name", "short_name", "size_text", "industry_text", "financing_text"],
            "recruiter": ["name", "title", "company_text"], "workplace": ["address_text"]
        ]
        func text(_ value: Any?) -> String? {
            guard let value = value as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        func truncated(_ value: String) -> Bool { value.hasSuffix("...") || value.hasSuffix("…") }
        func normalize(_ value: String) -> String {
            value.folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .filter { !$0.isWhitespace && !$0.isPunctuation }
        }
        let oldTitle = text(jsonValue(at: ["job", "title"], in: original))
        let newTitle = text(jsonValue(at: ["job", "title"], in: candidate))
        if let oldTitle, let newTitle, normalize(oldTitle) != normalize(newTitle) {
            return (nil, [], ["job.title"])
        }
        var enriched: [String] = [], conflicts: [String] = []
        for section in fields.keys.sorted() {
            for field in fields[section] ?? [] {
                let path = [section, field], label = path.joined(separator: ".")
                let old = jsonValue(at: path, in: original), new = jsonValue(at: path, in: candidate)
                if field == "page_tags" {
                    guard let incomingArray = new as? [String], !incomingArray.isEmpty else { continue }
                    let oldArray = old as? [String]
                    if oldArray == nil || oldArray?.isEmpty == true { setJSON(incomingArray, at: path, in: &original); enriched.append(label) }
                    else if oldArray != incomingArray { conflicts.append(label) }
                    continue
                }
                guard let value = text(new) else { continue }
                let previous = text(old)
                if label == "company.name" {
                    guard !truncated(value), !incoming.metadata.errors.contains("desktop_company_name_truncated"),
                          previous != value else { continue }
                    setJSON(value, at: path, in: &original)
                    enriched.append(label)
                    continue
                }
                let isCompanyShortName = label == "company.short_name"
                if isCompanyShortName && truncated(value) { continue }
                guard let previous else { setJSON(new as? String ?? value, at: path, in: &original); enriched.append(label); continue }
                if isCompanyShortName && truncated(previous) {
                    let prefix = previous.hasSuffix("...") ? String(previous.dropLast(3)) : String(previous.dropLast())
                    let normalizedPrefix = normalize(prefix)
                    if !normalizedPrefix.isEmpty && normalize(value).hasPrefix(normalizedPrefix) { setJSON(new as? String ?? value, at: path, in: &original); enriched.append(label) }
                    else { conflicts.append(label) }
                } else if previous != value {
                    conflicts.append(label)
                }
            }
        }
        guard !enriched.isEmpty else { return (nil, [], conflicts) }
        let paths = ["job.title", "job.salary_text", "job.location_text", "job.experience_text", "job.education_text", "job.description", "job.page_tags", "company.name", "company.short_name", "company.size_text", "company.industry_text", "company.financing_text", "recruiter.name", "recruiter.title", "recruiter.company_text", "workplace.address_text"]
        let missing = paths.filter { path in
            let value = jsonValue(at: path.components(separatedBy: "."), in: original)
            if value == nil || value is NSNull { return true }
            if value is String { return text(value) == nil }
            if let values = value as? [String] { return values.isEmpty }
            return false
        }
        setJSON(missing, at: ["metadata", "missing_fields"], in: &original)
        let core = ["job.title", "job.salary_text", "job.location_text", "job.experience_text", "job.education_text", "job.description", "company.name"]
        let full = core.allSatisfy { path in
            guard let value = text(jsonValue(at: path.components(separatedBy: "."), in: original)) else { return false }
            return path != "company.name" || !truncated(value)
        }
        let any = ["job.title", "job.salary_text", "job.description", "company.name", "company.short_name"].contains { text(jsonValue(at: $0.components(separatedBy: "."), in: original)) != nil }
        setJSON(full ? "success" : (any ? "partial" : "error"), at: ["metadata", "status"], in: &original)
        if enriched.contains("company.name"), let errors = jsonValue(at: ["metadata", "errors"], in: original) as? [String] {
            setJSON(errors.filter { $0 != "desktop_company_name_truncated" }, at: ["metadata", "errors"], in: &original)
        }
        let data = try JSONSerialization.data(withJSONObject: original, options: [.sortedKeys, .withoutEscapingSlashes])
        let json = String(decoding: data, as: UTF8.self)
        _ = try decodePosting(json)
        return (json, enriched, conflicts)
    }

    func updateInboxManagement(inboxID: String, collectionStatus: InboxCollectionStatus, applicationID: String?, expectedRevision: String?) throws -> JobInboxItem {
        try database.queue.write { db in
            let current = try requiredInbox(id: inboxID, db: db)
            try requireInboxRevision(current, expectedRevision: expectedRevision)
            try validateInboxLink(applicationID, db: db)
            let updated = JobInboxItem(
                schemaVersion: current.schemaVersion, id: current.id, captureSource: current.captureSource,
                capturedAt: current.capturedAt, collectionStatus: collectionStatus,
                applicationID: applicationID, posting: current.posting
            )
            try validate(inbox: updated)
            if try hasUnifiedPostings(db), current.applicationID != applicationID {
                guard let oldRow = try Row.fetchOne(db, sql: "SELECT p.id, p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id WHERE i.id = ?", arguments: [inboxID]) else {
                    throw SQLiteProjectRepositoryError.inboxNotFound(inboxID)
                }
                let oldID: String = oldRow["id"]
                let oldJSON: String = oldRow["posting_json"]
                let newID: String
                if let applicationID {
                    guard let target = try Row.fetchOne(db, sql: "SELECT p.id, p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id WHERE a.id = ?", arguments: [applicationID]) else {
                        throw SQLiteProjectRepositoryError.applicationNotFound(applicationID)
                    }
                    newID = target["id"]
                    let targetJSON: String = target["posting_json"]
                    let merge = try UnifiedPostingMerge.merge(primary: targetJSON, secondary: oldJSON)
                    _ = try decodePosting(merge.postingJSON)
                    try db.execute(sql: "UPDATE job_postings SET posting_json = ? WHERE id = ?", arguments: [merge.postingJSON, newID])
                    for conflict in merge.conflicts {
                        try db.execute(sql: "INSERT INTO posting_migration_conflicts (posting_id, inbox_id, field_path, primary_json, secondary_json) VALUES (?, ?, ?, ?, ?)", arguments: [newID, inboxID, conflict.path, conflict.primaryJSON, conflict.secondaryJSON])
                    }
                } else {
                    newID = "inbox:" + inboxID + ":" + UUID().uuidString
                    try db.execute(sql: "INSERT INTO job_postings (id, posting_json) VALUES (?, ?)", arguments: [newID, oldJSON])
                }
                try db.execute(sql: "UPDATE inbox_items SET collection_status = ?, application_id = ?, posting_id = ? WHERE id = ?", arguments: [collectionStatus.rawValue, applicationID, newID, inboxID])
                try deletePostingIfUnreferenced(id: oldID, db: db)
                return try requiredInbox(id: inboxID, db: db)
            }
            try db.execute(sql: "UPDATE inbox_items SET collection_status = ?, application_id = ? WHERE id = ?", arguments: [collectionStatus.rawValue, applicationID, inboxID])
            return updated
        }
    }

    func deleteInbox(id: String, expectedRevision: String?) throws {
        try database.queue.write { db in
            let current = try requiredInbox(id: id, db: db)
            try requireInboxRevision(current, expectedRevision: expectedRevision)
            try db.execute(sql: "DELETE FROM inbox_items WHERE id = ?", arguments: [id])
            guard db.changesCount > 0 else { throw SQLiteProjectRepositoryError.inboxNotFound(id) }
        }
    }

    /// Deletes only the caller's explicit Inbox IDs. Every record, revision,
    /// and Application link is checked before the first DELETE; the enclosing
    /// SQLite transaction rolls every deletion back if a later SQL operation
    /// fails.
    func deleteInboxItems(_ items: [SQLiteInboxDeletionItem]) throws -> SQLiteInboxBulkDeletionOutcome {
        guard !items.isEmpty else {
            throw SQLiteProjectRepositoryError.invalidData("待删除 Inbox 列表不能为空")
        }
        let requestedIDs = items.map(\.inboxID)
        guard Set(requestedIDs).count == requestedIDs.count else {
            throw SQLiteProjectRepositoryError.invalidData("待删除 Inbox ID 不能重复")
        }
        guard items.allSatisfy({ !$0.expectedRevision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw SQLiteProjectRepositoryError.invalidData("每条 Inbox 都必须提供 expected_revision")
        }

        return try database.queue.write { db in
            // ProjectDatabase configures DatabaseQueue.write as the sole
            // transaction boundary. Do not start a nested transaction here.
            let currentItems = try items.map { request -> JobInboxItem in
                let current = try requiredInbox(id: request.inboxID, db: db)
                try requireInboxRevision(current, expectedRevision: request.expectedRevision)
                guard current.applicationID == nil else {
                    throw SQLiteProjectRepositoryError.invalidData("Inbox \(current.id) 已关联 Application，不能删除")
                }
                return current
            }

            for item in currentItems {
                try db.execute(sql: "DELETE FROM inbox_items WHERE id = ? AND application_id IS NULL", arguments: [item.id])
                guard db.changesCount == 1 else {
                    throw SQLiteProjectRepositoryError.staleInbox
                }
            }
            return SQLiteInboxBulkDeletionOutcome(deletedInboxIDs: requestedIDs, deletedCount: requestedIDs.count)
        }
    }

    func updateInboxStatuses(_ items: [InboxStatusUpdateItem]) throws -> InboxStatusUpdateOutcome {
        guard (1...50).contains(items.count), Set(items.map(\.inboxID)).count == items.count,
              items.allSatisfy({ !$0.expectedRevision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw SQLiteProjectRepositoryError.invalidData("Inbox 列表无效、ID 重复或缺少 revision")
        }
        return try database.queue.write { db in
            let current = try items.map { request in
                let item = try requiredInbox(id: request.inboxID, db: db)
                try requireInboxRevision(item, expectedRevision: request.expectedRevision)
                guard item.applicationID == nil else { throw SQLiteProjectRepositoryError.invalidData("Inbox \(item.id) 已关联 Application") }
                return item
            }
            var updated = 0
            var results: [InboxStatusUpdateOutcome.Item] = []
            for (request, item) in zip(items, current) {
                if item.collectionStatus != request.collectionStatus {
                    try db.execute(sql: "UPDATE inbox_items SET collection_status = ? WHERE id = ? AND application_id IS NULL", arguments: [request.collectionStatus.rawValue, item.id])
                    guard db.changesCount == 1 else { throw SQLiteProjectRepositoryError.staleInbox }
                    updated += 1
                }
                let latest = try requiredInbox(id: item.id, db: db)
                guard let revision = InboxRevision.value(for: latest) else { throw SQLiteProjectRepositoryError.invalidData("无法计算 Inbox revision") }
                results.append(.init(inboxID: item.id, revision: revision))
            }
            return .init(updatedCount: updated, unchangedCount: items.count - updated, items: results)
        }
    }

    /// Atomically creates the Application and its real applied Event, then
    /// links the source Inbox item. DatabaseQueue.write is the sole
    /// transaction boundary; any failure rolls back all three changes.
    func convertInboxToApplication(_ request: SQLiteInboxConversionRequest) throws -> SQLiteInboxConversionOutcome {
        try database.queue.write { db in
            let record = try requiredInboxRecord(id: request.inboxID, db: db)
            let inbox = record.item

            // A prior committed conversion is persistent idempotency. It wins
            // over a stale retry revision because this invocation makes no
            // additional write.
            if let applicationID = inbox.applicationID {
                guard let existingApplication = try Row.fetchOne(db, sql: applicationSelect(db) + " WHERE a.id = ?", arguments: [applicationID]).map(SQLiteProjectLoader.application(from:)) else {
                    throw ProjectDatabaseError.invalidDatabase("Inbox \(inbox.id) 指向不存在的 Application")
                }
                guard let eventRow = try Row.fetchOne(
                    db,
                    sql: "SELECT * FROM events WHERE application_id = ? AND type = 'applied' ORDER BY date ASC, id ASC LIMIT 1",
                    arguments: [applicationID]
                ) else {
                    throw ProjectDatabaseError.invalidDatabase("Inbox \(inbox.id) 关联的 Application 缺少 applied Event")
                }
                let existingEvent = try SQLiteProjectLoader.event(from: eventRow)
                try validateExistingConversion(
                    application: existingApplication,
                    event: existingEvent,
                    request: request
                )
                return SQLiteInboxConversionOutcome(
                    status: .alreadyConverted,
                    inboxID: inbox.id,
                    applicationID: applicationID,
                    eventID: existingEvent.id,
                    possibleDuplicateApplicationID: nil
                )
            }

            try requireInboxRevision(inbox, expectedRevision: request.expectedInboxRevision)
            try validateConversion(tracking: request.tracking, event: request.event)

            let existingApplications = try Row.fetchAll(db, sql: applicationSelect(db) + " ORDER BY a.id")
                .map(SQLiteProjectLoader.application(from:))
            if let duplicateID = exactDuplicateApplicationID(for: inbox.posting, in: existingApplications) {
                // Do not infer that the pre-existing Application belongs to
                // this Inbox item. The caller must resolve it explicitly.
                return SQLiteInboxConversionOutcome(
                    status: .possibleDuplicate,
                    inboxID: inbox.id,
                    applicationID: nil,
                    eventID: nil,
                    possibleDuplicateApplicationID: duplicateID
                )
            }

            let applicationID = try allocatedID(nil, prefix: "app_", from: existingApplications.map(\.id))
            let eventID = try allocatedID(nil, prefix: "evt_", from: try String.fetchAll(db, sql: "SELECT id FROM events"))
            let tracking = ApplicationTracking(
                status: request.tracking.status, stage: request.tracking.stage, priority: request.tracking.priority,
                appliedDate: request.tracking.appliedDate, lastUpdated: DateOnly.string(from: now()),
                nextFollowUp: request.tracking.nextFollowUp, contactText: request.tracking.contactText,
                sourceText: request.tracking.sourceText
            )
            let application = JobApplication(
                schemaVersion: "2.0", id: applicationID, postingOrigin: postingOrigin(for: inbox.captureSource),
                posting: inbox.posting, assessment: request.assessment, tracking: tracking
            )
            try validate(application: application)

            // record.postingJSON comes straight from the Inbox row and is not
            // decoded/re-encoded on its path into applications.posting_json.
            let sharedPostingID: String?
            if try hasUnifiedPostings(db) {
                guard let value = try String.fetchOne(db, sql: "SELECT posting_id FROM inbox_items WHERE id = ?", arguments: [inbox.id]) else {
                    throw SQLiteProjectRepositoryError.inboxNotFound(inbox.id)
                }
                sharedPostingID = value
            } else {
                sharedPostingID = nil
            }
            try insert(application: application, postingJSON: record.postingJSON, postingID: sharedPostingID, into: db)
            let event = JobEvent(
                id: eventID, applicationID: applicationID, date: request.event.date,
                type: request.event.type, detail: request.event.detail, source: request.event.source
            )
            try validate(event: event)
            try insert(event: event, into: db)
            try db.execute(sql: "UPDATE inbox_items SET application_id = ? WHERE id = ? AND application_id IS NULL", arguments: [applicationID, inbox.id])
            guard db.changesCount == 1 else {
                throw SQLiteProjectRepositoryError.staleInbox
            }
            try verifyCommittedConversion(
                inboxID: inbox.id,
                applicationID: applicationID,
                eventID: eventID,
                db: db
            )
            return SQLiteInboxConversionOutcome(
                status: .created,
                inboxID: inbox.id,
                applicationID: applicationID,
                eventID: eventID,
                possibleDuplicateApplicationID: nil
            )
        }
    }

    func replaceApplicationPosting(_ request: ApplicationPostingReplacementRequest) throws -> ApplicationPostingReplacementOutcome {
        try database.queue.write { db in
            guard try hasUnifiedPostings(db) else { throw ProjectWriteError.unsupportedStorageFormat }
            let application = try requiredApplication(id: request.applicationID, db: db)
            let inbox = try requiredInbox(id: request.inboxID, db: db)
            guard let oldID = try String.fetchOne(db, sql: "SELECT posting_id FROM applications WHERE id = ?", arguments: [application.id]),
                  let targetID = try String.fetchOne(db, sql: "SELECT posting_id FROM inbox_items WHERE id = ?", arguments: [inbox.id]) else {
                throw ProjectDatabaseError.invalidDatabase("Application 或 Inbox 缺少 Posting 关联")
            }

            // A committed link is the durable retry marker, as in Inbox conversion.
            let replay = inbox.applicationID == application.id
            if replay {
                guard oldID == targetID else {
                    throw ProjectDatabaseError.invalidDatabase("已关联的 Application 和 Inbox 指向不同的 Posting")
                }
            } else {
                try requireApplicationRevision(application, expectedRevision: request.expectedApplicationRevision)
                try requireInboxRevision(inbox, expectedRevision: request.expectedInboxRevision)

                guard inbox.applicationID == nil else {
                    throw SQLiteProjectRepositoryError.postingReplacementConflict("目标 Inbox 已关联到其他 Application。")
                }
                let linkedInbox = try String.fetchOne(db, sql: "SELECT id FROM inbox_items WHERE application_id = ? LIMIT 1", arguments: [application.id])
                guard oldID == targetID || linkedInbox == nil else {
                    throw SQLiteProjectRepositoryError.postingReplacementConflict("Application 已关联到另一个 Inbox。")
                }
                guard try String.fetchOne(db, sql: "SELECT id FROM applications WHERE posting_id = ? AND id != ? LIMIT 1", arguments: [targetID, application.id]) == nil else {
                    throw SQLiteProjectRepositoryError.postingReplacementConflict("目标 Posting 已被其他 Application 使用。")
                }
                guard sameJobForPostingReplacement(application.posting, inbox.posting) else {
                    throw SQLiteProjectRepositoryError.postingReplacementConflict("无法确认 Application 和 Inbox 对应同一个岗位。")
                }

                if oldID != targetID {
                    try db.execute(sql: "UPDATE applications SET posting_id = ? WHERE id = ?", arguments: [targetID, application.id])
                    guard db.changesCount == 1 else { throw SQLiteProjectRepositoryError.staleApplication }
                }
                try db.execute(sql: "UPDATE inbox_items SET application_id = ? WHERE id = ? AND application_id IS NULL", arguments: [application.id, inbox.id])
                guard db.changesCount == 1 else { throw SQLiteProjectRepositoryError.staleInbox }
                if oldID != targetID { try deletePostingIfUnreferenced(id: oldID, db: db) }
            }

            let updatedApplication = replay ? application : try requiredApplication(id: application.id, db: db)
            let updatedInbox = replay ? inbox : try requiredInbox(id: inbox.id, db: db)
            guard let inboxRevision = InboxRevision.value(for: updatedInbox) else {
                throw SQLiteProjectRepositoryError.invalidData("无法计算 Inbox Revision。")
            }
            return .init(applicationID: application.id, inboxID: inbox.id, postingID: targetID,
                         applicationRevision: ApplicationRevision.value(for: updatedApplication),
                         inboxRevision: inboxRevision, idempotentReplay: replay)
        }
    }

    private func sameJobForPostingReplacement(_ current: ApplicationPosting, _ target: ApplicationPosting) -> Bool {
        if let currentID = InboxApplicationHistoryMatchService.bossJobID(from: current.metadata.sourceURL),
           let targetID = InboxApplicationHistoryMatchService.bossJobID(from: target.metadata.sourceURL) {
            return currentID == targetID
        }

        // Legacy imports may have no job-detail URL. Require matching titles
        // and an explicit company name or short name in common.
        guard let title = normalizedText(current.job.title), title == normalizedText(target.job.title) else { return false }
        let currentNames = Set([current.company.name, current.company.shortName].compactMap(normalizedText))
        let targetNames = Set([target.company.name, target.company.shortName].compactMap(normalizedText))
        return !currentNames.isDisjoint(with: targetNames)
    }

    private func deletePostingIfUnreferenced(id: String, db: Database) throws {
        try db.execute(sql: """
            DELETE FROM job_postings WHERE id = ?
                AND NOT EXISTS (SELECT 1 FROM applications WHERE posting_id = ?)
                AND NOT EXISTS (SELECT 1 FROM inbox_items WHERE posting_id = ?)
                AND NOT EXISTS (SELECT 1 FROM posting_migration_conflicts WHERE posting_id = ?)
            """, arguments: [id, id, id, id])
    }

    // MARK: SQL mapping and validation

    private func hasUnifiedPostings(_ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'job_postings')") ?? false
    }

    private func applicationSelect(_ db: Database) throws -> String {
        try hasUnifiedPostings(db)
            ? "SELECT a.*, p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id"
            : "SELECT a.* FROM applications a"
    }

    private func inboxSelect(_ db: Database) throws -> String {
        try hasUnifiedPostings(db)
            ? "SELECT i.*, p.posting_json FROM inbox_items i JOIN job_postings p ON p.id = i.posting_id"
            : "SELECT i.* FROM inbox_items i"
    }

    private func requiredApplication(id: String, db: Database) throws -> JobApplication {
        guard let row = try Row.fetchOne(db, sql: applicationSelect(db) + " WHERE a.id = ?", arguments: [id]) else {
            throw SQLiteProjectRepositoryError.applicationNotFound(id)
        }
        return try SQLiteProjectLoader.application(from: row)
    }

    private func requiredApplicationRecord(id: String, db: Database) throws -> (application: JobApplication, postingJSON: String) {
        guard let row = try Row.fetchOne(db, sql: applicationSelect(db) + " WHERE a.id = ?", arguments: [id]) else {
            throw SQLiteProjectRepositoryError.applicationNotFound(id)
        }
        return (try SQLiteProjectLoader.application(from: row), try SQLiteProjectLoader.value(row, "posting_json"))
    }

    private func requiredInbox(id: String, db: Database) throws -> JobInboxItem {
        guard let row = try Row.fetchOne(db, sql: inboxSelect(db) + " WHERE i.id = ?", arguments: [id]) else {
            throw SQLiteProjectRepositoryError.inboxNotFound(id)
        }
        return try SQLiteProjectLoader.inboxItem(from: row)
    }

    private func requiredInboxRecord(id: String, db: Database) throws -> (item: JobInboxItem, postingJSON: String) {
        guard let row = try Row.fetchOne(db, sql: inboxSelect(db) + " WHERE i.id = ?", arguments: [id]) else {
            throw SQLiteProjectRepositoryError.inboxNotFound(id)
        }
        let item = try SQLiteProjectLoader.inboxItem(from: row)
        let postingJSON: String = try SQLiteProjectLoader.value(row, "posting_json")
        return (item, postingJSON)
    }

    private func insert(application: JobApplication, postingJSON: String, postingID: String? = nil, into db: Database) throws {
        let unified = try hasUnifiedPostings(db)
        let resolvedPostingID = postingID ?? "application:" + application.id
        if unified && postingID == nil {
            try db.execute(sql: "INSERT INTO job_postings (id, posting_json) VALUES (?, ?)", arguments: [resolvedPostingID, postingJSON])
        }
        let postingColumn = unified ? "posting_id" : "posting_json"
        try db.execute(sql: """
            INSERT INTO applications (id, schema_version, posting_origin, \(postingColumn), notes, status, stage, priority, applied_date, last_updated, next_follow_up, contact_text, source_text)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [
                application.id, application.schemaVersion, application.postingOrigin, unified ? resolvedPostingID : postingJSON,
                application.assessment.notes, application.tracking.status,
                application.tracking.stage, application.tracking.priority, application.tracking.appliedDate,
                application.tracking.lastUpdated, application.tracking.nextFollowUp,
                application.tracking.contactText, application.tracking.sourceText,
            ])
        if try db.columns(in: "applications").contains(where: { $0.name == "match_score" }) {
            let assessment = application.assessment
            guard assessment.matchScore.map({ (0...100).contains($0) }) ?? true,
                  assessment.scoreOrigin.map({ ["legacy_mapped", "evaluated"].contains($0) }) ?? true,
                  assessment.eligibility.map({ ["eligible", "needs_verification", "excluded"].contains($0) }) ?? true,
                  assessment.ratingPolicyVersion.map({ $0 > 0 }) ?? true,
                  (assessment.matchScore == nil) == (assessment.scoreOrigin == nil) else {
                throw SQLiteProjectRepositoryError.invalidData("评分或来源无效")
            }
            try db.execute(sql: "UPDATE applications SET match_score = ?, score_origin = ?, eligibility = ?, rating_policy_version = ? WHERE id = ?", arguments: [assessment.matchScore, assessment.scoreOrigin, assessment.eligibility, assessment.ratingPolicyVersion, application.id])
        } else if application.assessment.matchScore != nil || application.assessment.scoreOrigin != nil || application.assessment.eligibility != nil || application.assessment.ratingPolicyVersion != nil {
            throw SQLiteProjectRepositoryError.invalidData("评分数据库尚未升级至 v5")
        }
    }

    private func insert(event: JobEvent, into db: Database) throws {
        try db.execute(sql: "INSERT INTO events (id, application_id, date, type, detail, source) VALUES (?, ?, ?, ?, ?, ?)", arguments: [event.id, event.applicationID, event.date, event.type, event.detail, event.source])
    }

    private func insert(inbox item: JobInboxItem, postingJSON: String, into db: Database) throws {
        if try hasUnifiedPostings(db) {
            let postingID: String
            if let applicationID = item.applicationID {
                guard let row = try Row.fetchOne(db, sql: "SELECT p.id, p.posting_json FROM applications a JOIN job_postings p ON p.id = a.posting_id WHERE a.id = ?", arguments: [applicationID]) else {
                    throw SQLiteProjectRepositoryError.applicationNotFound(applicationID)
                }
                postingID = row["id"]
                let current: String = row["posting_json"]
                let merged = try UnifiedPostingMerge.merge(primary: current, secondary: postingJSON)
                if merged.postingJSON != current {
                    try db.execute(sql: "UPDATE job_postings SET posting_json = ? WHERE id = ?", arguments: [merged.postingJSON, postingID])
                }
                for conflict in merged.conflicts {
                    try db.execute(sql: "INSERT INTO posting_migration_conflicts (posting_id, inbox_id, field_path, primary_json, secondary_json) VALUES (?, ?, ?, ?, ?)", arguments: [postingID, item.id, conflict.path, conflict.primaryJSON, conflict.secondaryJSON])
                }
            } else {
                postingID = "inbox:" + item.id
                try db.execute(sql: "INSERT INTO job_postings (id, posting_json) VALUES (?, ?)", arguments: [postingID, postingJSON])
            }
            try db.execute(sql: "INSERT INTO inbox_items (id, schema_version, capture_source, captured_at, collection_status, application_id, posting_id) VALUES (?, ?, ?, ?, ?, ?, ?)", arguments: [item.id, item.schemaVersion, item.captureSource.rawValue, item.capturedAt, item.collectionStatus.rawValue, item.applicationID, postingID])
        } else {
            try db.execute(sql: "INSERT INTO inbox_items (id, schema_version, capture_source, captured_at, collection_status, application_id, posting_json) VALUES (?, ?, ?, ?, ?, ?, ?)", arguments: [item.id, item.schemaVersion, item.captureSource.rawValue, item.capturedAt, item.collectionStatus.rawValue, item.applicationID, postingJSON])
        }
    }

    private func requireApplicationRevision(_ current: JobApplication, expectedRevision: String?) throws {
        if let expectedRevision, expectedRevision != ApplicationRevision.value(for: current) {
            throw SQLiteProjectRepositoryError.staleApplication
        }
    }

    private func requireInboxRevision(_ current: JobInboxItem, expectedRevision: String?) throws {
        if let expectedRevision, expectedRevision != InboxRevision.value(for: current) {
            throw SQLiteProjectRepositoryError.staleInbox
        }
    }

    private func validate(application: JobApplication) throws {
        guard application.schemaVersion == "2.0", isValidID(application.id, prefix: "app_"),
              !application.postingOrigin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              validStatuses.contains(application.tracking.status), validPriorities.contains(application.tracking.priority) else {
            throw SQLiteProjectRepositoryError.invalidData("Application Schema v2 required fields 无效")
        }
        for date in [application.tracking.appliedDate, application.tracking.lastUpdated, application.tracking.nextFollowUp] {
            if let date, DateOnly.date(from: date) == nil {
                throw SQLiteProjectRepositoryError.invalidData("tracking 日期必须为 YYYY-MM-DD")
            }
        }
        let metadataStatus = application.posting.metadata.status
        let validMetadataStatus = application.postingOrigin == "legacy_import"
            ? metadataStatus == nil
            : metadataStatus.map { ["success", "partial", "blocked", "error"].contains($0) } ?? false
        guard validMetadataStatus else { throw SQLiteProjectRepositoryError.invalidData("posting.metadata.status 无效") }
    }

    private func validate(event: JobEvent) throws {
        guard isValidID(event.id, prefix: "evt_"), DateOnly.date(from: event.date) != nil,
              !event.type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !event.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SQLiteProjectRepositoryError.invalidData("Event 字段无效")
        }
    }

    private func validate(inbox: JobInboxItem) throws {
        guard inbox.schemaVersion == "1.0", isValidID(inbox.id, prefix: "inbox_"), parseISO8601(inbox.capturedAt) != nil else {
            throw SQLiteProjectRepositoryError.invalidData("Inbox Schema v1 required fields 无效")
        }
    }

    private func validateConversion(tracking: ApplicationTracking, event: ApplicationCreationEvent) throws {
        guard tracking.status == "applied", let appliedDate = tracking.appliedDate, DateOnly.date(from: appliedDate) != nil else {
            throw SQLiteProjectRepositoryError.invalidData("Inbox 转换只接受 status=applied 且具有有效 applied_date 的 Tracking")
        }
        guard event.type == "applied", event.date == appliedDate else {
            throw SQLiteProjectRepositoryError.invalidData("转换 Event 必须为 applied，且日期必须等于 applied_date")
        }
        guard DateOnly.date(from: event.date) != nil,
              !event.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SQLiteProjectRepositoryError.invalidData("转换 Event 字段无效")
        }
    }

    /// A retry of an already committed conversion is idempotent only when it
    /// describes that same persisted conversion. This prevents a stale caller
    /// from treating the durable Inbox link as permission to overwrite the
    /// user-entered assessment, tracking, or applied event.
    private func validateExistingConversion(
        application: JobApplication,
        event: JobEvent,
        request: SQLiteInboxConversionRequest
    ) throws {
        try validateConversion(tracking: request.tracking, event: request.event)
        guard application.assessment == request.assessment else {
            throw SQLiteProjectRepositoryError.conversionConflict("Assessment 不一致")
        }
        guard sameConversionTracking(application.tracking, request.tracking) else {
            throw SQLiteProjectRepositoryError.conversionConflict("Tracking 不一致")
        }
        guard event.type == request.event.type,
              event.date == request.event.date,
              event.detail == request.event.detail,
              event.source == request.event.source else {
            throw SQLiteProjectRepositoryError.conversionConflict("applied Event 不一致")
        }
    }

    private func sameConversionTracking(_ persisted: ApplicationTracking, _ requested: ApplicationTracking) -> Bool {
        persisted.status == requested.status &&
            persisted.stage == requested.stage &&
            persisted.priority == requested.priority &&
            persisted.appliedDate == requested.appliedDate &&
            persisted.nextFollowUp == requested.nextFollowUp &&
            persisted.contactText == requested.contactText &&
            persisted.sourceText == requested.sourceText
    }

    private func verifyCommittedConversion(inboxID: String, applicationID: String, eventID: String, db: Database) throws {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM applications WHERE id = ?)", arguments: [applicationID]) == true,
              try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM events WHERE id = ? AND application_id = ? AND type = 'applied')", arguments: [eventID, applicationID]) == true,
              try String.fetchOne(db, sql: "SELECT application_id FROM inbox_items WHERE id = ?", arguments: [inboxID]) == applicationID else {
            throw ProjectDatabaseError.invalidDatabase("Inbox 转换后的关联验证失败")
        }
    }

    private func validateInboxLink(_ applicationID: String?, db: Database) throws {
        guard let applicationID else { return }
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM applications WHERE id = ?)", arguments: [applicationID]) == true else {
            throw SQLiteProjectRepositoryError.invalidData("application_id 不存在")
        }
    }

    private func authoritativePostingJSON(posting: ApplicationPosting, rawPostingJSON: String?) throws -> String {
        guard let rawPostingJSON else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return String(decoding: try encoder.encode(posting), as: UTF8.self)
        }
        guard let data = rawPostingJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              JSONSerialization.isValidJSONObject(object),
              let decoded = try? JSONDecoder().decode(ApplicationPosting.self, from: data), decoded == posting else {
            throw SQLiteProjectRepositoryError.invalidData("raw posting_json 与 Posting 不一致或无效")
        }
        return rawPostingJSON
    }

    private func postingObject(from rawPostingJSON: String) throws -> [String: Any] {
        guard let data = rawPostingJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SQLiteProjectRepositoryError.invalidData("posting_json 无法作为对象更新")
        }
        return object
    }

    private func decodePosting(_ rawPostingJSON: String) throws -> ApplicationPosting {
        guard let data = rawPostingJSON.data(using: .utf8) else {
            throw SQLiteProjectRepositoryError.invalidData("posting_json 不是 UTF-8")
        }
        do {
            return try JSONDecoder().decode(ApplicationPosting.self, from: data)
        } catch {
            throw SQLiteProjectRepositoryError.invalidData("更新后的 posting_json 不符合 Schema：\(error.localizedDescription)")
        }
    }

    private func jsonValue(for value: ApplicationUpdateValue) -> Any {
        switch value {
        case let .string(value): value
        case let .strings(value): value
        case let .integer(value): value
        case .null: NSNull()
        }
    }

    private func jsonValue(at path: [String], in object: [String: Any]) -> Any? {
        guard let head = path.first else { return object }
        guard path.count > 1 else { return object[head] }
        guard let child = object[head] as? [String: Any] else { return nil }
        return jsonValue(at: Array(path.dropFirst()), in: child)
    }

    private func setJSON(_ value: Any, at path: [String], in object: inout [String: Any]) {
        guard let head = path.first else { return }
        guard path.count > 1 else { object[head] = value; return }
        var child = object[head] as? [String: Any] ?? [:]
        setJSON(value, at: Array(path.dropFirst()), in: &child)
        object[head] = child
    }

    private func equalJSON(_ lhs: Any?, _ rhs: Any) -> Bool {
        (lhs as? NSObject)?.isEqual(rhs) ?? false
    }

    private func isNullJSON(_ value: Any?) -> Bool {
        value == nil || value is NSNull
    }

    private func stringJSON(_ value: Any?) -> String? { value as? String }

    private func optionalStringJSON(_ value: Any) -> String? {
        value is NSNull ? nil : value as? String
    }

    private func replacing(
        _ current: ApplicationTracking,
        status: String? = nil,
        stage: String?? = nil,
        priority: String? = nil,
        appliedDate: String?? = nil,
        lastUpdated: String?? = nil,
        nextFollowUp: String?? = nil,
        contactText: String?? = nil,
        sourceText: String?? = nil
    ) -> ApplicationTracking {
        ApplicationTracking(
            status: status ?? current.status,
            stage: stage ?? current.stage,
            priority: priority ?? current.priority,
            appliedDate: appliedDate ?? current.appliedDate,
            lastUpdated: lastUpdated ?? current.lastUpdated,
            nextFollowUp: nextFollowUp ?? current.nextFollowUp,
            contactText: contactText ?? current.contactText,
            sourceText: sourceText ?? current.sourceText
        )
    }

    private func allocatedID(_ requestedID: String?, prefix: String, from existingIDs: [String]) throws -> String {
        if let requestedID {
            guard isValidID(requestedID, prefix: prefix) else {
                throw SQLiteProjectRepositoryError.invalidData("\(prefix) ID 格式无效")
            }
            guard !existingIDs.contains(requestedID) else { throw SQLiteProjectRepositoryError.duplicateID(requestedID) }
            return requestedID
        }
        let highest = existingIDs.compactMap { id -> Int? in
            guard id.hasPrefix(prefix), let number = Int(id.dropFirst(prefix.count)) else { return nil }
            return number
        }.max() ?? 0
        return String(format: "\(prefix)%04d", highest + 1)
    }

    private func isValidID(_ value: String, prefix: String) -> Bool {
        guard value.hasPrefix(prefix), let number = Int(value.dropFirst(prefix.count)) else { return false }
        return number >= 0
    }

    private func trackingWithCurrentTimestamp(_ tracking: ApplicationTracking) -> ApplicationTracking {
        ApplicationTracking(
            status: tracking.status, stage: tracking.stage, priority: tracking.priority,
            appliedDate: tracking.appliedDate, lastUpdated: DateOnly.string(from: now()),
            nextFollowUp: tracking.nextFollowUp, contactText: tracking.contactText, sourceText: tracking.sourceText
        )
    }

    private func updatedAssessment(_ current: ApplicationAssessment, changes: ApplicationChanges) -> ApplicationAssessment {
        var assessment = current
        assessment.notes = applying(changes.notes, to: current.notes)
        return assessment
    }

    private func updatedTracking(_ current: ApplicationTracking, changes: ApplicationChanges) -> ApplicationTracking {
        ApplicationTracking(
            status: changes.status ?? current.status,
            stage: applying(changes.stage, to: current.stage),
            priority: changes.priority ?? current.priority,
            appliedDate: current.appliedDate,
            lastUpdated: DateOnly.string(from: now()),
            nextFollowUp: applying(changes.nextFollowUp, to: current.nextFollowUp),
            contactText: applying(changes.contactText, to: current.contactText),
            sourceText: applying(changes.sourceText, to: current.sourceText)
        )
    }

    private func applying(_ change: OptionalFieldChange, to current: String?) -> String? {
        switch change {
        case .unchanged: current
        case let .changed(value): value
        }
    }

    private func updateDetail(changes: ApplicationChanges) -> String {
        var fields: [String] = []
        if changes.priority != nil { fields.append("priority") }
        if changes.status != nil { fields.append("status") }
        if changes.stage != .unchanged { fields.append("stage") }
        if changes.nextFollowUp != .unchanged { fields.append("next_follow_up") }
        if changes.contactText != .unchanged { fields.append("contact_text") }
        if changes.sourceText != .unchanged { fields.append("source_text") }
        if changes.notes != .unchanged { fields.append("notes") }
        return "Updated: \(fields.joined(separator: ", "))"
    }

    private func exactDuplicateApplicationID(for posting: ApplicationPosting, in applications: [JobApplication]) -> String? {
        guard let sourceURL = normalizedBossURL(posting.metadata.sourceURL) else { return nil }
        return applications.first { normalizedBossURL($0.posting.metadata.sourceURL) == sourceURL }?.id
    }

    private func exactDuplicateInboxID(for posting: ApplicationPosting, in items: [JobInboxItem]) -> String? {
        guard let sourceURL = normalizedInboxURL(posting.metadata.sourceURL) else { return nil }
        return items.first { normalizedInboxURL($0.posting.metadata.sourceURL) == sourceURL }?.id
    }

    private func postingOrigin(for source: InboxCaptureSource) -> String {
        switch source {
        case .safariDOM: "boss_capture"
        case .iPhoneOCR: "iphone_ocr_capture"
        }
    }

    private func similarApplicationIDs(for posting: ApplicationPosting, in applications: [JobApplication]) -> [String] {
        similarIDs(company: posting.company.name ?? posting.company.shortName, title: posting.job.title, candidates: applications.map { ($0.id, $0.posting) })
    }

    private func similarInboxIDs(for posting: ApplicationPosting, in items: [JobInboxItem]) -> [String] {
        similarIDs(company: posting.company.name ?? posting.company.shortName, title: posting.job.title, candidates: items.map { ($0.id, $0.posting) })
    }

    private func similarIDs(company: String?, title: String?, candidates: [(String, ApplicationPosting)]) -> [String] {
        guard let company = normalizedText(company), let title = normalizedText(title) else { return [] }
        return candidates.compactMap { id, posting in
            let candidateCompany = normalizedText(posting.company.name ?? posting.company.shortName)
            let candidateTitle = normalizedText(posting.job.title)
            return candidateCompany == company && candidateTitle == title ? id : nil
        }
    }

    private func normalizedBossURL(_ value: String?) -> String? {
        guard let value, var components = URLComponents(string: value),
              let host = components.host?.lowercased(), host == "zhipin.com" || host.hasSuffix(".zhipin.com") else { return nil }
        components.scheme = "https"; components.host = host; components.fragment = nil
        components.queryItems = components.queryItems?.filter { $0.name != "sid" && $0.name != "_security_check" }
        if components.path.count > 1, components.path.hasSuffix("/") { components.path.removeLast() }
        return components.url?.absoluteString
    }

    private func normalizedInboxURL(_ value: String?) -> String? {
        guard let value, var components = URLComponents(string: value) else { return nil }
        components.fragment = nil
        return components.url?.absoluteString
    }

    private func normalizedText(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).lowercased()
        return normalized.isEmpty ? nil : normalized
    }

    private func parseISO8601(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    private let validStatuses: Set<String> = ["applied", "active", "offer", "rejected", "paused", "withdrawn"]
    private let validPriorities: Set<String> = ["high", "medium", "low", "watch"]
    private let allowedUpdatePaths: Set<String> = [
        "posting.job.title", "posting.job.salary_text", "posting.job.location_text", "posting.job.experience_text", "posting.job.education_text", "posting.job.description", "posting.job.page_tags",
        "posting.company.name", "posting.company.short_name", "posting.company.size_text", "posting.company.industry_text", "posting.company.financing_text",
        "posting.recruiter.name", "posting.recruiter.title", "posting.recruiter.company_text", "posting.workplace.address_text",
        "posting.metadata.source_url", "posting.metadata.extracted_at", "posting.metadata.status", "posting.metadata.schema_version", "posting.metadata.missing_fields", "posting.metadata.errors",
        "assessment.match_score", "assessment.score_origin", "assessment.eligibility", "assessment.rating_policy_version", "assessment.notes", "tracking.status", "tracking.stage", "tracking.priority", "tracking.applied_date", "tracking.next_follow_up", "tracking.contact_text", "tracking.source_text",
    ]
}
