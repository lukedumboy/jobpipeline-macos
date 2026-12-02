import Foundation

/// A narrow, versioned protocol shared only by the containing app and its
/// native Safari extension. The extension can enqueue a posting, but it never
/// receives a project URL or writes project JSONL directly.
enum NativeJobInboxIPC {
    static let appGroupIdentifier = "group.com.example.JobPipeline"
    static let requestNotification = "com.example.JobPipeline.native-inbox.request"
    static let resultNotification = "com.example.JobPipeline.native-inbox.result"
    // The host and extension both require v2 for save requests and results.
    static let protocolVersion = 2

    static func containerURL(fileManager: FileManager = .default) -> URL? {
        fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
    }

    static func requestURL(operationID: String, in containerURL: URL) -> URL {
        containerURL.appendingPathComponent("NativeJobInbox/requests", isDirectory: true)
            .appendingPathComponent("\(operationID).json")
    }

    static func resultURL(operationID: String, in containerURL: URL) -> URL {
        containerURL.appendingPathComponent("NativeJobInbox/results", isDirectory: true)
            .appendingPathComponent("\(operationID).json")
    }

    static func prepareDirectories(in containerURL: URL, fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(
            at: containerURL.appendingPathComponent("NativeJobInbox/requests", isDirectory: true),
            withIntermediateDirectories: true
        )
        try fileManager.createDirectory(
            at: containerURL.appendingPathComponent("NativeJobInbox/results", isDirectory: true),
            withIntermediateDirectories: true
        )
    }

    static func postDarwinNotification(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString),
            nil,
            nil,
            true
        )
    }
}

struct NativeJobInboxSaveRequest: Codable, Hashable {
    let protocolVersion: Int
    let operationID: String
    let capturedAt: String
    let posting: NativeJobInboxPosting
    var companyNameSource: String? = nil

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case operationID = "operation_id"
        case capturedAt = "captured_at"
        case companyNameSource = "company_name_source"
        case posting
    }
}

struct NativeJobInboxSaveResult: Codable, Hashable {
    enum Status: String, Codable, Hashable {
        case created
        case existing
        case enriched
        case failed
    }

    let protocolVersion: Int
    let operationID: String
    let status: Status
    let inboxID: String?
    let similarInboxIDs: [String]
    let errorCode: String?
    let message: String?
    var enrichedFields: [String]? = nil
    var conflictingFields: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case operationID = "operation_id"
        case status
        case inboxID = "inbox_id"
        case similarInboxIDs = "similar_inbox_ids"
        case errorCode = "error_code"
        case message
        case enrichedFields = "enriched_fields"
        case conflictingFields = "conflicting_fields"
    }
}

struct NativeJobInboxPosting: Codable, Hashable {
    let job: Job
    let company: Company
    let recruiter: Recruiter
    let workplace: Workplace
    let metadata: Metadata

    struct Job: Codable, Hashable {
        let title: String?
        let salaryText: String?
        let locationText: String?
        let experienceText: String?
        let educationText: String?
        let description: String?
        let pageTags: [String]?

        enum CodingKeys: String, CodingKey {
            case title, description
            case salaryText = "salary_text"
            case locationText = "location_text"
            case experienceText = "experience_text"
            case educationText = "education_text"
            case pageTags = "page_tags"
        }
    }

    struct Company: Codable, Hashable {
        let name: String?
        let shortName: String?
        let sizeText: String?
        let industryText: String?
        let financingText: String?

        enum CodingKeys: String, CodingKey {
            case name
            case shortName = "short_name"
            case sizeText = "size_text"
            case industryText = "industry_text"
            case financingText = "financing_text"
        }
    }

    struct Recruiter: Codable, Hashable {
        let name: String?
        let title: String?
        let companyText: String?

        enum CodingKeys: String, CodingKey {
            case name, title
            case companyText = "company_text"
        }
    }

    struct Workplace: Codable, Hashable {
        let addressText: String?

        enum CodingKeys: String, CodingKey {
            case addressText = "address_text"
        }
    }

    struct Metadata: Codable, Hashable {
        let sourceURL: String?
        let extractedAt: String?
        let status: String?
        let schemaVersion: String?
        let missingFields: [String]
        let errors: [String]

        enum CodingKeys: String, CodingKey {
            case sourceURL = "source_url"
            case extractedAt = "extracted_at"
            case status
            case schemaVersion = "schema_version"
            case missingFields = "missing_fields"
            case errors
        }
    }
}
