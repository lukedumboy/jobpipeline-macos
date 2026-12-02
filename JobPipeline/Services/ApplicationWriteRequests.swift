import Foundation

enum ProjectWriteError: LocalizedError, Equatable {
    var displayMessage: String {
        switch self {
        case .permissionDenied: String(localized: "error.application.permission")
        case .staleApplication: String(localized: "error.application.stale")
        case let .invalidData(message): String(localized: "error.application.invalid", defaultValue: "Validation failed before saving: \(message)")
        case .applicationNotFound: String(localized: "error.application.notFound")
        case .staleEvent: String(localized: "error.application.staleEvent")
        case let .writeFailed(message): String(localized: "error.application.write", defaultValue: "Could not save: \(message)")
        case let .databaseWriteFailed(message): String(localized: "error.application.transaction", defaultValue: "The SQLite transaction did not complete: \(message)")
        case .unsavedApplicationChanges: String(localized: "error.application.unsaved")
        case .unsupportedStorageFormat: String(localized: "error.application.storage")
        }
    }

    case permissionDenied
    case staleApplication
    case invalidData(String)
    case applicationNotFound
    case staleEvent
    case writeFailed(String)
    case databaseWriteFailed(String)
    case unsavedApplicationChanges
    case unsupportedStorageFormat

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
        case .staleEvent:
            return "有待删除事件在你编辑期间已被其他工具修改或删除。请重新加载最新数据后再编辑。"
        case let .writeFailed(message):
            return "保存失败：\(message)"
        case let .databaseWriteFailed(message):
            return "SQLite 事务未完成：\(message)"
        case .unsavedApplicationChanges:
            return "存在未保存的岗位编辑。请先保存或放弃修改后再通过 MCP 创建岗位。"
        case .unsupportedStorageFormat:
            return "当前项目存储格式不支持此操作。"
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
    case integer(Int)
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode(Int.self) { self = .integer(value) }
        else { self = .strings(try container.decode([String].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self { case let .string(value): try container.encode(value); case let .strings(value): try container.encode(value); case let .integer(value): try container.encode(value); case .null: try container.encodeNil() }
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
