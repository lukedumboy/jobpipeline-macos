import Foundation

enum ProjectWriteError: LocalizedError, Equatable {
    case permissionDenied
    case staleApplication
    case invalidData(String)
    case applicationNotFound
    case duplicateApplicationID
    case staleEvent
    case malformedJSONL(String)
    case writeFailed(String)
    case unsavedApplicationChanges

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "需要重新授权项目目录以启用编辑功能。"
        case .staleApplication:
            return "这个岗位在你编辑期间已被其他工具修改。请重新加载最新数据后再编辑。"
        case let .invalidData(message):
            return "保存前校验失败：\(message)"
        case .applicationNotFound:
            return "未找到要保存的岗位。"
        case .duplicateApplicationID:
            return "岗位 ID 不唯一，拒绝保存。"
        case .staleEvent:
            return "有待删除事件在你编辑期间已被其他工具修改或删除。请重新加载最新数据后再编辑。"
        case let .malformedJSONL(file):
            return "\(file) 格式无效，未写入任何数据。"
        case let .writeFailed(message):
            return "保存失败，已尝试恢复原始文件：\(message)"
        case .unsavedApplicationChanges:
            return "存在未保存的岗位编辑。请先保存或放弃修改后再通过 MCP 创建岗位。"
        }
    }
}

/// Payload accepted by the App bridge for one MCP-originated creation.
/// It intentionally has no project path: ProjectStore always supplies the
/// currently authorized project root.
struct ApplicationCreationRequest: Codable, Hashable {
    let posting: ApplicationPosting
    let assessment: ApplicationAssessment
    let tracking: ApplicationCreationTracking
    let event: ApplicationCreationEvent?
}

struct ApplicationCreationTracking: Codable, Hashable {
    let status: String
    let stage: String?
    let priority: String
    let appliedDate: String?
    let nextFollowUp: String?
    let contactText: String?
    let sourceText: String?

    enum CodingKeys: String, CodingKey {
        case status, stage, priority
        case appliedDate = "applied_date"
        case nextFollowUp = "next_follow_up"
        case contactText = "contact_text"
        case sourceText = "source_text"
    }
}

struct ApplicationCreationEvent: Codable, Hashable {
    let date: String
    let type: String
    let detail: String?
    let source: String
}

struct ApplicationCreationOutcome: Codable, Hashable {
    let created: Bool
    let applicationID: String
    let eventID: String?
    let status: String?
    let similarApplicationIDs: [String]

    enum CodingKeys: String, CodingKey {
        case created
        case applicationID = "application_id"
        case eventID = "event_id"
        case status
        case similarApplicationIDs = "similar_application_ids"
    }
}

enum ApplicationUpdateValue: Codable, Hashable {
    case string(String)
    case strings([String])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else { self = .strings(try container.decode([String].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self { case let .string(value): try container.encode(value); case let .strings(value): try container.encode(value); case .null: try container.encodeNil() }
    }
}

struct ApplicationUpdateOperation: Codable, Hashable {
    let path: String
    let value: ApplicationUpdateValue
}

struct ApplicationUpdateRequest: Codable, Hashable {
    let applicationID: String
    let operations: [ApplicationUpdateOperation]
    let postingMode: String
    let expectedRevision: String?
    let event: ApplicationCreationEvent?

    enum CodingKeys: String, CodingKey {
        case applicationID = "application_id"
        case operations
        case postingMode = "posting_mode"
        case expectedRevision = "expected_revision"
        case event
    }
}

struct ApplicationUpdateOutcome: Codable, Hashable {
    let updated: Bool
    let applicationID: String
    let changedFields: [String]
    let eventID: String?
    let status: String

    enum CodingKeys: String, CodingKey {
        case updated
        case applicationID = "application_id"
        case changedFields = "changed_fields"
        case eventID = "event_id"
        case status
    }
}

struct ProjectWriter {
    private let fileManager: FileManager
    private let now: () -> Date

    init(fileManager: FileManager = .default, now: @escaping () -> Date = Date.init) {
        self.fileManager = fileManager
        self.now = now
    }

    func save(draft: ApplicationDraft, deletingEventIDs: Set<JobEvent.ID> = [], rootURL: URL) throws {
        let applicationsURL = rootURL.appendingPathComponent("data/applications.jsonl")
        let eventsURL = rootURL.appendingPathComponent("data/events.jsonl")
        guard fileManager.isWritableFile(atPath: applicationsURL.path(percentEncoded: false)), fileManager.isWritableFile(atPath: eventsURL.path(percentEncoded: false)) else {
            throw ProjectWriteError.permissionDenied
        }

        let originalApplications = try Data(contentsOf: applicationsURL)
        let originalEvents = try Data(contentsOf: eventsURL)
        var applications = try JSONLDocument(data: originalApplications, fileName: applicationsURL.lastPathComponent)
        var events = try JSONLDocument(data: originalEvents, fileName: eventsURL.lastPathComponent)

        let matches = applications.rows.indices.filter { applications.rows[$0].object["id"] as? String == draft.applicationID }
        guard matches.count == 1 else {
            throw matches.isEmpty ? ProjectWriteError.applicationNotFound : ProjectWriteError.duplicateApplicationID
        }
        let applicationIndex = matches[0]
        var application = applications.rows[applicationIndex].object
        guard optionalString(value(at: ["tracking", "last_updated"], in: application)) == draft.originalLastUpdated else {
            throw ProjectWriteError.staleApplication
        }

        let changes = draft.changes
        let hasApplicationChanges = !changes.isEmpty
        guard hasApplicationChanges || !deletingEventIDs.isEmpty else { return }

        let matchingDeletedEventIDs = events.rows.compactMap { row -> JobEvent.ID? in
            guard let id = row.object["id"] as? String, deletingEventIDs.contains(id) else { return nil }
            return id
        }
        guard matchingDeletedEventIDs.count == deletingEventIDs.count,
              Set(matchingDeletedEventIDs) == deletingEventIDs else {
            throw ProjectWriteError.staleEvent
        }
        events.rows.removeAll { row in
            guard let id = row.object["id"] as? String else { return false }
            return deletingEventIDs.contains(id)
        }

        if hasApplicationChanges {
            apply(changes: changes, to: &application)
            set(DateOnly.string(from: now()), at: ["tracking", "last_updated"], in: &application)
            let event = makeUpdateEvent(
                events: events.rows.map(\.object),
                applicationID: draft.applicationID,
                date: DateOnly.string(from: now()),
                detail: changeDetail(changes: changes, original: applications.rows[applicationIndex].object)
            )
            applications.rows[applicationIndex] = try JSONLRow(object: application, sourceLine: serialize(application))
            events.rows.append(try JSONLRow(object: event, sourceLine: serialize(event)))
        }

        let candidateApplications = applications.encodedData()
        let candidateEvents = events.encodedData()
        try validate(applications: applications.rows.map(\.object), events: events.rows.map(\.object))
        _ = try JSONLDocument(data: candidateApplications, fileName: applicationsURL.lastPathComponent)
        _ = try JSONLDocument(data: candidateEvents, fileName: eventsURL.lastPathComponent)

        var applicationsReplaced = false
        do {
            if hasApplicationChanges {
                try atomicReplace(target: applicationsURL, contents: candidateApplications)
                applicationsReplaced = true
            }
            try atomicReplace(target: eventsURL, contents: candidateEvents)
        } catch {
            if applicationsReplaced { try? atomicReplace(target: applicationsURL, contents: originalApplications) }
            throw ProjectWriteError.writeFailed(error.localizedDescription)
        }
    }

    /// Creates an application through the same full-document validation and
    /// atomic replacement path used by normal App edits. A matching BOSS URL is
    /// considered the same posting; name/title-only matches are returned as
    /// warnings and do not block a distinct posting.
    func create(request: ApplicationCreationRequest, rootURL: URL) throws -> ApplicationCreationOutcome {
        let applicationsURL = rootURL.appendingPathComponent("data/applications.jsonl")
        let eventsURL = rootURL.appendingPathComponent("data/events.jsonl")
        guard fileManager.isWritableFile(atPath: applicationsURL.path(percentEncoded: false)),
              fileManager.isWritableFile(atPath: eventsURL.path(percentEncoded: false)) else {
            throw ProjectWriteError.permissionDenied
        }
        if request.tracking.appliedDate != nil, request.event == nil {
            throw ProjectWriteError.invalidData("首次记录投递日期时必须同时追加对应 Event")
        }

        let originalApplications = try Data(contentsOf: applicationsURL)
        let originalEvents = try Data(contentsOf: eventsURL)
        var applications = try JSONLDocument(data: originalApplications, fileName: applicationsURL.lastPathComponent)
        var events = try JSONLDocument(data: originalEvents, fileName: eventsURL.lastPathComponent)

        let duplicate = existingApplicationID(for: request.posting, in: applications.rows.map(\.object))
        let similarIDs = similarApplicationIDs(for: request.posting, in: applications.rows.map(\.object))
        if let duplicate {
            let status = applications.rows.first(where: { $0.object["id"] as? String == duplicate })
                .flatMap { optionalString(value(at: ["tracking", "status"], in: $0.object)) }
            return ApplicationCreationOutcome(created: false, applicationID: duplicate, eventID: nil, status: status, similarApplicationIDs: similarIDs)
        }

        let applicationID = nextApplicationID(applications.rows.map(\.object))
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
            postingOrigin: "boss_capture",
            posting: request.posting,
            assessment: request.assessment,
            tracking: tracking
        )
        let applicationObject = try object(from: application)
        applications.rows.append(try JSONLRow(object: applicationObject, sourceLine: serialize(applicationObject)))

        var eventID: String?
        if let inputEvent = request.event {
            let event = [
                "id": nextEventID(events.rows.map(\.object)),
                "application_id": applicationID,
                "date": inputEvent.date,
                "type": inputEvent.type,
                "detail": inputEvent.detail ?? NSNull(),
                "source": inputEvent.source,
            ] as [String: Any]
            eventID = event["id"] as? String
            events.rows.append(try JSONLRow(object: event, sourceLine: serialize(event)))
        }

        let candidateApplications = applications.encodedData()
        let candidateEvents = events.encodedData()
        try validate(applications: applications.rows.map(\.object), events: events.rows.map(\.object))
        _ = try JSONLDocument(data: candidateApplications, fileName: applicationsURL.lastPathComponent)
        _ = try JSONLDocument(data: candidateEvents, fileName: eventsURL.lastPathComponent)

        var applicationsReplaced = false
        do {
            try atomicReplace(target: applicationsURL, contents: candidateApplications)
            applicationsReplaced = true
            if request.event != nil {
                try atomicReplace(target: eventsURL, contents: candidateEvents)
            }
        } catch {
            if applicationsReplaced { try? atomicReplace(target: applicationsURL, contents: originalApplications) }
            throw ProjectWriteError.writeFailed(error.localizedDescription)
        }

        return ApplicationCreationOutcome(created: true, applicationID: applicationID, eventID: eventID, status: tracking.status, similarApplicationIDs: similarIDs)
    }

    func update(request: ApplicationUpdateRequest, rootURL: URL) throws -> ApplicationUpdateOutcome {
        let applicationsURL = rootURL.appendingPathComponent("data/applications.jsonl")
        let eventsURL = rootURL.appendingPathComponent("data/events.jsonl")
        guard fileManager.isWritableFile(atPath: applicationsURL.path(percentEncoded: false)), fileManager.isWritableFile(atPath: eventsURL.path(percentEncoded: false)) else { throw ProjectWriteError.permissionDenied }
        let originalApplications = try Data(contentsOf: applicationsURL)
        let originalEvents = try Data(contentsOf: eventsURL)
        var applications = try JSONLDocument(data: originalApplications, fileName: applicationsURL.lastPathComponent)
        var events = try JSONLDocument(data: originalEvents, fileName: eventsURL.lastPathComponent)
        let matches = applications.rows.indices.filter { applications.rows[$0].object["id"] as? String == request.applicationID }
        guard matches.count == 1 else { throw matches.isEmpty ? ProjectWriteError.applicationNotFound : ProjectWriteError.duplicateApplicationID }
        let index = matches[0]
        var application = applications.rows[index].object
        let currentRevision = try revision(for: application)
        if let expectedRevision = request.expectedRevision, expectedRevision != currentRevision { throw ProjectWriteError.staleApplication }

        var changed: [String] = []
        var requiresAppliedEvent = false
        for operation in request.operations {
            guard allowedUpdatePaths.contains(operation.path) else { throw ProjectWriteError.invalidData("不允许更新字段：\(operation.path)") }
            if operation.path == "assessment.rating", case let .string(rating) = operation.value,
               !["A+", "A", "A-", "B+", "B", "B-", "C"].contains(rating) {
                throw ProjectWriteError.invalidData("assessment.rating 无效")
            }
            let old = value(at: operation.path.split(separator: ".").map(String.init), in: application)
            let new = updateAnyValue(operation.value)
            if request.postingMode == "fill_missing", operation.path.hasPrefix("posting."), !isNull(old) { continue }
            if operation.path == "tracking.applied_date", !isNull(old), !equalJSONValue(old, new) {
                throw ProjectWriteError.invalidData("tracking.applied_date 已存在，不能通过 MCP 更新覆盖原始投递日期")
            }
            if request.postingMode == "replace_provided", operation.path == "posting.job.title" || operation.path == "posting.company.name" {
                if let old = optionalString(old), let new = optionalString(new), normalizedText(old) != normalizedText(new) { throw ProjectWriteError.invalidData("posting_conflict: 岗位或公司与现有记录不一致") }
            }
            if !equalJSONValue(old, new) {
                if operation.path == "tracking.applied_date", isNull(old), !isNull(new) {
                    requiresAppliedEvent = true
                }
                set(new, at: operation.path.split(separator: ".").map(String.init), in: &application)
                changed.append(operation.path)
            }
        }
        if !["fill_missing", "replace_provided"].contains(request.postingMode) { throw ProjectWriteError.invalidData("posting_mode 无效") }
        if requiresAppliedEvent, request.event == nil {
            throw ProjectWriteError.invalidData("首次记录投递日期时必须同时追加对应 Event")
        }
        if !changed.isEmpty { set(DateOnly.string(from: now()), at: ["tracking", "last_updated"], in: &application) }

        var eventID: String?
        if let input = request.event {
            let event: [String: Any] = ["id": nextEventID(events.rows.map(\.object)), "application_id": request.applicationID, "date": input.date, "type": input.type, "detail": input.detail ?? NSNull(), "source": input.source]
            eventID = event["id"] as? String
            events.rows.append(try JSONLRow(object: event, sourceLine: serialize(event)))
        }
        guard !changed.isEmpty || eventID != nil else {
            return ApplicationUpdateOutcome(updated: false, applicationID: request.applicationID, changedFields: [], eventID: nil, status: optionalString(value(at: ["tracking", "status"], in: application)) ?? "")
        }
        applications.rows[index] = try JSONLRow(object: application, sourceLine: serialize(application))
        let candidateApplications = applications.encodedData(); let candidateEvents = events.encodedData()
        try validate(applications: applications.rows.map(\.object), events: events.rows.map(\.object))
        var applicationsReplaced = false
        do {
            try atomicReplace(target: applicationsURL, contents: candidateApplications); applicationsReplaced = true
            if eventID != nil { try atomicReplace(target: eventsURL, contents: candidateEvents) }
        } catch {
            if applicationsReplaced { try? atomicReplace(target: applicationsURL, contents: originalApplications) }
            throw ProjectWriteError.writeFailed(error.localizedDescription)
        }
        return ApplicationUpdateOutcome(updated: true, applicationID: request.applicationID, changedFields: changed, eventID: eventID, status: optionalString(value(at: ["tracking", "status"], in: application)) ?? "")
    }

    private var allowedUpdatePaths: Set<String> { [
        "posting.job.title", "posting.job.salary_text", "posting.job.location_text", "posting.job.experience_text", "posting.job.education_text", "posting.job.description", "posting.job.page_tags",
        "posting.company.name", "posting.company.short_name", "posting.company.size_text", "posting.company.industry_text", "posting.company.financing_text",
        "posting.recruiter.name", "posting.recruiter.title", "posting.recruiter.company_text", "posting.workplace.address_text",
        "posting.metadata.source_url", "posting.metadata.extracted_at", "posting.metadata.status", "posting.metadata.schema_version", "posting.metadata.missing_fields", "posting.metadata.errors",
        "assessment.rating", "assessment.notes", "tracking.status", "tracking.stage", "tracking.priority", "tracking.applied_date", "tracking.next_follow_up", "tracking.contact_text", "tracking.source_text"
    ] }

    private func updateAnyValue(_ value: ApplicationUpdateValue) -> Any { switch value { case let .string(value): value; case let .strings(value): value; case .null: NSNull() } }
    private func equalJSONValue(_ lhs: Any?, _ rhs: Any) -> Bool { (lhs as? NSObject)?.isEqual(rhs) ?? false }
    private func revision(for object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        return ApplicationRevision.value(for: try JSONDecoder().decode(JobApplication.self, from: data))
    }

    private func apply(changes: ApplicationChanges, to object: inout [String: Any]) {
        if let priority = changes.priority { set(priority, at: ["tracking", "priority"], in: &object) }
        if let status = changes.status { set(status, at: ["tracking", "status"], in: &object) }
        apply(changes.stage, path: ["tracking", "stage"], to: &object)
        apply(changes.nextFollowUp, path: ["tracking", "next_follow_up"], to: &object)
        apply(changes.contactText, path: ["tracking", "contact_text"], to: &object)
        apply(changes.sourceText, path: ["tracking", "source_text"], to: &object)
        apply(changes.rating, path: ["assessment", "rating"], to: &object)
        apply(changes.notes, path: ["assessment", "notes"], to: &object)
    }

    private func apply(_ change: OptionalFieldChange, path: [String], to object: inout [String: Any]) {
        guard case let .changed(value) = change else { return }
        set(value ?? NSNull(), at: path, in: &object)
    }

    private func makeUpdateEvent(events: [[String: Any]], applicationID: String, date: String, detail: String) -> [String: Any] {
        [
            "id": nextEventID(events),
            "application_id": applicationID,
            "date": date,
            "type": "application_updated",
            "detail": detail,
            "source": "native_app",
        ]
    }

    private func nextEventID(_ events: [[String: Any]]) -> String {
        let highest = events.compactMap { event -> Int? in
            guard let id = event["id"] as? String, id.hasPrefix("evt_"), let number = Int(id.dropFirst(4)) else { return nil }
            return number
        }.max() ?? 0
        return String(format: "evt_%04d", highest + 1)
    }

    private func nextApplicationID(_ applications: [[String: Any]]) -> String {
        let highest = applications.compactMap { application -> Int? in
            guard let id = application["id"] as? String, id.hasPrefix("app_"), let number = Int(id.dropFirst(4)) else { return nil }
            return number
        }.max() ?? 0
        return String(format: "app_%04d", highest + 1)
    }

    private func existingApplicationID(for posting: ApplicationPosting, in applications: [[String: Any]]) -> String? {
        guard let sourceURL = normalizedBossURL(posting.metadata.sourceURL) else { return nil }
        return applications.first { application in
            normalizedBossURL(optionalString(value(at: ["posting", "metadata", "source_url"], in: application))) == sourceURL
        }?["id"] as? String
    }

    private func similarApplicationIDs(for posting: ApplicationPosting, in applications: [[String: Any]]) -> [String] {
        guard let company = normalizedText(posting.company.name ?? posting.company.shortName),
              let title = normalizedText(posting.job.title) else { return [] }
        return applications.compactMap { application in
            let existingCompany = optionalString(value(at: ["posting", "company", "name"], in: application))
                ?? optionalString(value(at: ["posting", "company", "short_name"], in: application))
            let existingTitle = optionalString(value(at: ["posting", "job", "title"], in: application))
            guard normalizedText(existingCompany) == company, normalizedText(existingTitle) == title else { return nil }
            return application["id"] as? String
        }
    }

    private func normalizedText(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .lowercased()
        return normalized.isEmpty ? nil : normalized
    }

    private func normalizedBossURL(_ value: String?) -> String? {
        guard let value, var components = URLComponents(string: value),
              let host = components.host?.lowercased(), host == "zhipin.com" || host.hasSuffix(".zhipin.com") else { return nil }
        components.scheme = "https"
        components.host = host
        components.fragment = nil
        components.queryItems = components.queryItems?.filter { $0.name != "sid" && $0.name != "_security_check" }
        if components.path.count > 1, components.path.hasSuffix("/") { components.path.removeLast() }
        return components.url?.absoluteString
    }

    private func object(from application: JobApplication) throws -> [String: Any] {
        let job = application.posting.job
        let company = application.posting.company
        let recruiter = application.posting.recruiter
        let workplace = application.posting.workplace
        let metadata = application.posting.metadata
        let tracking = application.tracking
        let jobObject: [String: Any] = [
            "title": job.title ?? NSNull(), "salary_text": job.salaryText ?? NSNull(),
            "location_text": job.locationText ?? NSNull(), "experience_text": job.experienceText ?? NSNull(),
            "education_text": job.educationText ?? NSNull(), "description": job.description ?? NSNull(),
            "page_tags": job.pageTags ?? NSNull(),
        ]
        let companyObject: [String: Any] = [
            "name": company.name ?? NSNull(), "short_name": company.shortName ?? NSNull(),
            "size_text": company.sizeText ?? NSNull(), "industry_text": company.industryText ?? NSNull(),
            "financing_text": company.financingText ?? NSNull(),
        ]
        let recruiterObject: [String: Any] = ["name": recruiter.name ?? NSNull(), "title": recruiter.title ?? NSNull(), "company_text": recruiter.companyText ?? NSNull()]
        let workplaceObject: [String: Any] = ["address_text": workplace.addressText ?? NSNull()]
        let metadataObject: [String: Any] = [
            "source_url": metadata.sourceURL ?? NSNull(), "extracted_at": metadata.extractedAt ?? NSNull(),
            "status": metadata.status ?? NSNull(), "schema_version": metadata.schemaVersion ?? NSNull(),
            "missing_fields": metadata.missingFields, "errors": metadata.errors,
        ]
        let postingObject: [String: Any] = ["job": jobObject, "company": companyObject, "recruiter": recruiterObject, "workplace": workplaceObject, "metadata": metadataObject]
        let assessmentObject: [String: Any] = ["rating": application.assessment.rating ?? NSNull(), "notes": application.assessment.notes ?? NSNull()]
        let trackingObject: [String: Any] = [
            "status": tracking.status, "stage": tracking.stage ?? NSNull(), "priority": tracking.priority,
            "applied_date": tracking.appliedDate ?? NSNull(), "last_updated": tracking.lastUpdated ?? NSNull(),
            "next_follow_up": tracking.nextFollowUp ?? NSNull(), "contact_text": tracking.contactText ?? NSNull(),
            "source_text": tracking.sourceText ?? NSNull(),
        ]
        return [
            "schema_version": application.schemaVersion,
            "id": application.id,
            "posting_origin": application.postingOrigin,
            "posting": postingObject,
            "assessment": assessmentObject,
            "tracking": trackingObject,
        ]
    }

    private func changeDetail(changes: ApplicationChanges, original: [String: Any]) -> String {
        var details: [String] = []
        if let priority = changes.priority { details.append("Priority: \(display(value(at: ["tracking", "priority"], in: original))) → \(priority)") }
        if let status = changes.status { details.append("Status: \(display(value(at: ["tracking", "status"], in: original))) → \(status)") }
        append(change: changes.stage, label: "Stage", original: value(at: ["tracking", "stage"], in: original), to: &details)
        append(change: changes.nextFollowUp, label: "Next follow-up", original: value(at: ["tracking", "next_follow_up"], in: original), to: &details)
        append(change: changes.contactText, label: "Contact", original: value(at: ["tracking", "contact_text"], in: original), to: &details)
        append(change: changes.sourceText, label: "Source", original: value(at: ["tracking", "source_text"], in: original), to: &details)
        append(change: changes.rating, label: "Rating", original: value(at: ["assessment", "rating"], in: original), to: &details)
        if case .changed = changes.notes { details.append("Notes updated") }
        return details.joined(separator: "; ")
    }

    private func append(change: OptionalFieldChange, label: String, original: Any?, to details: inout [String]) {
        guard case let .changed(value) = change else { return }
        details.append("\(label): \(display(original)) → \(value ?? "—")")
    }

    private func display(_ value: Any?) -> String {
        optionalString(value) ?? "—"
    }

    private func value(at path: [String], in object: [String: Any]) -> Any? {
        path.dropFirst().reduce(object[path[0]]) { partial, key in
            (partial as? [String: Any])?[key]
        }
    }

    private func set(_ value: Any, at path: [String], in object: inout [String: Any]) {
        guard let key = path.first else { return }
        guard path.count > 1 else {
            object[key] = value
            return
        }
        var child = object[key] as? [String: Any] ?? [:]
        set(value, at: Array(path.dropFirst()), in: &child)
        object[key] = child
    }

    private func serialize(_ object: [String: Any]) throws -> String {
        guard JSONSerialization.isValidJSONObject(object) else { throw ProjectWriteError.invalidData("JSON object 无法序列化") }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        guard let line = String(data: data, encoding: .utf8), !line.contains("\n") else {
            throw ProjectWriteError.invalidData("JSONL 行无法使用 UTF-8 编码")
        }
        return line
    }

    private func atomicReplace(target: URL, contents: Data) throws {
        let temporary = target.deletingLastPathComponent().appendingPathComponent(".native-app-\(UUID().uuidString).jsonl")
        try contents.write(to: temporary, options: .atomic)
        do {
            _ = try fileManager.replaceItemAt(target, withItemAt: temporary)
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }

    private func validate(applications: [[String: Any]], events: [[String: Any]]) throws {
        let appIDs = applications.compactMap { $0["id"] as? String }
        guard appIDs.count == applications.count, Set(appIDs).count == appIDs.count else { throw ProjectWriteError.duplicateApplicationID }
        for application in applications { try validateApplication(application) }

        let eventIDs = events.compactMap { $0["id"] as? String }
        guard eventIDs.count == events.count, Set(eventIDs).count == eventIDs.count else { throw ProjectWriteError.invalidData("event ID 重复或无效") }
        for event in events { try validateEvent(event, applicationIDs: Set(appIDs)) }
    }

    private func validateApplication(_ object: [String: Any]) throws {
        guard object["schema_version"] as? String == "2.0",
              let id = object["id"] as? String, id.matches("^app_[0-9]+$"),
              let postingOrigin = object["posting_origin"] as? String, !postingOrigin.isEmpty,
              let posting = object["posting"] as? [String: Any],
              let assessment = object["assessment"] as? [String: Any],
              let tracking = object["tracking"] as? [String: Any] else {
            throw ProjectWriteError.invalidData("Application Schema v2 required fields 或 ID 无效")
        }

        try validatePosting(posting, postingOrigin: postingOrigin)
        for key in ["rating", "notes"] {
            guard assessment[key] != nil, isNullableString(assessment[key]) else {
                throw ProjectWriteError.invalidData("assessment.\(key) 必须为字符串或 null")
            }
        }
        let requiredTracking = ["status", "stage", "priority", "applied_date", "last_updated", "next_follow_up", "contact_text", "source_text"]
        guard requiredTracking.allSatisfy({ tracking[$0] != nil }),
              let priority = tracking["priority"] as? String, ["high", "medium", "low", "watch"].contains(priority),
              let status = tracking["status"] as? String, ["applied", "active", "offer", "rejected", "paused", "withdrawn"].contains(status) else {
            throw ProjectWriteError.invalidData("tracking.priority 或 tracking.status 无效")
        }
        for key in ["stage", "contact_text", "source_text"] {
            guard isNullableString(tracking[key]) else { throw ProjectWriteError.invalidData("tracking.\(key) 必须为字符串或 null") }
        }
        for key in ["applied_date", "last_updated", "next_follow_up"] {
            if isNull(tracking[key]) { continue }
            guard let value = tracking[key] as? String, DateOnly.date(from: value) != nil else {
                throw ProjectWriteError.invalidData("tracking.\(key) 必须为 YYYY-MM-DD 或 null")
            }
        }
    }

    private func validatePosting(_ posting: [String: Any], postingOrigin: String) throws {
        guard let job = posting["job"] as? [String: Any],
              let company = posting["company"] as? [String: Any],
              let recruiter = posting["recruiter"] as? [String: Any],
              let workplace = posting["workplace"] as? [String: Any],
              let metadata = posting["metadata"] as? [String: Any] else {
            throw ProjectWriteError.invalidData("posting groups 无效")
        }
        try validateNullableStrings(job, keys: ["title", "salary_text", "location_text", "experience_text", "education_text", "description"], prefix: "posting.job")
        guard job["page_tags"] != nil, isNullableStringArray(job["page_tags"]) else { throw ProjectWriteError.invalidData("posting.job.page_tags 必须为字符串数组或 null") }
        try validateNullableStrings(company, keys: ["name", "short_name", "size_text", "industry_text", "financing_text"], prefix: "posting.company")
        try validateNullableStrings(recruiter, keys: ["name", "title", "company_text"], prefix: "posting.recruiter")
        try validateNullableStrings(workplace, keys: ["address_text"], prefix: "posting.workplace")
        try validateNullableStrings(metadata, keys: ["source_url", "extracted_at", "schema_version"], prefix: "posting.metadata")
        let status = metadata["status"]
        let validStatus: Bool
        if postingOrigin == "legacy_import" {
            validStatus = isNull(status)
        } else {
            validStatus = (status as? String).map { ["success", "partial", "blocked", "error"].contains($0) } ?? false
        }
        guard validStatus, metadata["missing_fields"] is [Any], metadata["errors"] is [Any] else {
            throw ProjectWriteError.invalidData("posting.metadata 无效")
        }
    }

    private func validateNullableStrings(_ object: [String: Any], keys: [String], prefix: String) throws {
        for key in keys {
            guard object[key] != nil, isNullableString(object[key]) else {
                throw ProjectWriteError.invalidData("\(prefix).\(key) 必须为字符串或 null")
            }
        }
    }

    private func validateEvent(_ object: [String: Any], applicationIDs: Set<String>) throws {
        let required = ["id", "application_id", "date", "type", "detail", "source"]
        guard required.allSatisfy({ object[$0] != nil }), let id = object["id"] as? String, id.matches("^evt_[0-9]+$"), let applicationID = object["application_id"] as? String, applicationIDs.contains(applicationID), let date = object["date"] as? String, DateOnly.date(from: date) != nil, let type = object["type"] as? String, !type.isEmpty, let source = object["source"] as? String, isNullableString(object["detail"]) else {
            throw ProjectWriteError.invalidData("event 字段无效")
        }
        _ = source
    }
}

private struct JSONLDocument {
    var rows: [JSONLRow]

    init(data: Data, fileName: String) throws {
        guard !data.isEmpty, data.last == 10, let text = String(data: data, encoding: .utf8) else {
            throw ProjectWriteError.malformedJSONL(fileName)
        }
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard rawLines.last?.isEmpty == true else { throw ProjectWriteError.malformedJSONL(fileName) }
        rows = try rawLines.dropLast().map { rawLine in
            let line = String(rawLine)
            guard !line.isEmpty, let data = line.data(using: .utf8) else {
                throw ProjectWriteError.malformedJSONL(fileName)
            }
            do {
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw ProjectWriteError.malformedJSONL(fileName)
                }
                return JSONLRow(object: object, sourceLine: line)
            } catch let error as ProjectWriteError {
                throw error
            } catch {
                throw ProjectWriteError.malformedJSONL(fileName)
            }
        }
    }

    func encodedData() -> Data {
        Data((rows.map(\.sourceLine).joined(separator: "\n") + "\n").utf8)
    }
}

private struct JSONLRow {
    let object: [String: Any]
    let sourceLine: String
}

private func optionalString(_ value: Any?) -> String? {
    value as? String
}

private func isNull(_ value: Any?) -> Bool {
    value == nil || value is NSNull
}

private func isNullableString(_ value: Any?) -> Bool {
    isNull(value) || value is String
}

private func isNullableStringArray(_ value: Any?) -> Bool {
    isNull(value) || (value as? [Any])?.allSatisfy { $0 is String } == true
}

private extension String {
    func matches(_ pattern: String) -> Bool {
        range(of: pattern, options: .regularExpression) != nil
    }
}
