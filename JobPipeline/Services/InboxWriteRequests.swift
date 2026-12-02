import Foundation

enum InboxWriteError: LocalizedError, Equatable {
    var displayMessage: String {
        switch self {
        case .permissionDenied: String(localized: "error.inbox.permission")
        case .staleInbox: String(localized: "error.inbox.stale")
        case .itemNotFound: String(localized: "error.inbox.notFound")
        case let .invalidData(message): String(localized: "error.inbox.invalid", defaultValue: "Job Inbox validation failed: \(message)")
        case let .writeFailed(message): String(localized: "error.inbox.write", defaultValue: "Could not write to Job Inbox: \(message)")
        }
    }

    case permissionDenied
    case staleInbox
    case itemNotFound
    case invalidData(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied: "需要重新授权项目目录以编辑 Job Inbox。"
        case .staleInbox: "Job Inbox 已被外部程序修改。请刷新后重试。"
        case .itemNotFound: "未找到要删除的 Inbox 记录。"
        case let .invalidData(message): "Job Inbox 校验失败：\(message)"
        case let .writeFailed(message): "Job Inbox 写入失败：\(message)"
        }
    }
}

struct InboxCreateRequest: Hashable {
    let captureSource: InboxCaptureSource
    let posting: ApplicationPosting
    let collectionStatus: InboxCollectionStatus
    let applicationID: String?
    /// The capture timestamp comes from the collection surface when available;
    /// direct UI callers may leave it unset and use the writer clock instead.
    let capturedAt: String?

    init(
        captureSource: InboxCaptureSource,
        posting: ApplicationPosting,
        collectionStatus: InboxCollectionStatus,
        applicationID: String?,
        capturedAt: String? = nil
    ) {
        self.captureSource = captureSource
        self.posting = posting
        self.collectionStatus = collectionStatus
        self.applicationID = applicationID
        self.capturedAt = capturedAt
    }
}

struct InboxCreateOutcome: Hashable {
    let created: Bool
    let inboxID: String
    let similarInboxIDs: [String]
    var enrichedFields: [String] = []
    var conflictingFields: [String] = []
    var didMutate: Bool { created || !enrichedFields.isEmpty }
}
