import Foundation

nonisolated enum InboxCaptureSource: String, Codable, CaseIterable, Hashable {
    case safariDOM = "safari_dom"
    case iPhoneOCR = "iphone_ocr"

    var displayName: String {
        switch self {
        case .safariDOM: "Safari DOM"
        case .iPhoneOCR: "iPhone OCR"
        }
    }
}

nonisolated enum InboxCollectionStatus: String, Codable, CaseIterable, Hashable {
    case collected
    case reviewed
    case dismissed

    var displayName: String {
        switch self {
        case .collected: String(localized: "inbox.collection.collected")
        case .reviewed: String(localized: "inbox.collection.reviewed")
        case .dismissed: String(localized: "inbox.collection.dismissed")
        }
    }
}

/// A captured job that deliberately remains outside the formal application pipeline.
nonisolated struct JobInboxItem: Codable, Identifiable, Hashable {
    let schemaVersion: String
    let id: String
    let captureSource: InboxCaptureSource
    let capturedAt: String
    let collectionStatus: InboxCollectionStatus
    let applicationID: String?
    let posting: ApplicationPosting

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case id
        case captureSource = "capture_source"
        case capturedAt = "captured_at"
        case collectionStatus = "collection_status"
        case applicationID = "application_id"
        case posting
    }

    var company: String { posting.company.name ?? posting.company.shortName ?? "未提供公司" }
    var role: String { posting.job.title ?? "未提供岗位" }
    var salary: String? { posting.job.salaryText }
}

struct InboxIDRequest: Codable, Hashable {
    let inboxID: String

    enum CodingKeys: String, CodingKey {
        case inboxID = "inbox_id"
    }
}
