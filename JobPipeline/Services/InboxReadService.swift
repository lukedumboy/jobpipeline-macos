import CryptoKit
import Foundation

enum InboxReadError: LocalizedError, Equatable {
    case noOpenProject
    case notFound(String)

    var errorDescription: String? {
        switch self {
        case .noOpenProject:
            return "JobPipeline 当前没有打开可读取的项目。"
        case let .notFound(inboxID):
            return "未找到 Job Inbox 记录：\(inboxID)。"
        }
    }
}

/// A deliberately small MCP list request. Full posting text remains available
/// only from get_inbox_item, matching the Application read API's disclosure model.
struct InboxListRequest: Codable, Hashable {
    let query: String?
    let captureSource: InboxCaptureSource?
    let collectionStatus: InboxCollectionStatus?
    let linkedToApplication: Bool?
    let limit: Int?
    let offset: Int?

    enum CodingKeys: String, CodingKey {
        case query, limit, offset
        case captureSource = "capture_source"
        case collectionStatus = "collection_status"
        case linkedToApplication = "linked_to_application"
    }
}

struct InboxProjectSummary: Codable, Hashable {
    let projectID: String
    let displayName: String

    enum CodingKeys: String, CodingKey {
        case projectID = "project_id"
        case displayName = "display_name"
    }
}

/// A read-only derived match; this does not establish an Inbox association.
struct InboxHistoryMatch: Codable, Hashable {
    struct Application: Codable, Hashable {
        let applicationID: String
        let company: String
        let role: String
        let status: String
        let stage: String?
        let appliedDate: String?
        enum CodingKeys: String, CodingKey {
            case company, role, status, stage
            case applicationID = "application_id"
            case appliedDate = "applied_date"
        }
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(applicationID, forKey: .applicationID)
            try container.encode(company, forKey: .company)
            try container.encode(role, forKey: .role)
            try container.encode(status, forKey: .status)
            try container.encode(stage, forKey: .stage)
            try container.encode(appliedDate, forKey: .appliedDate)
        }
    }
    let type: String
    let applications: [Application]

    init(_ match: InboxApplicationHistoryMatchService.Result) {
        let candidates: [JobApplication]
        switch match {
        case let .exact(application): type = "exact"; candidates = [application]
        case let .probable(applications): type = "probable"; candidates = applications
        case .none: type = "none"; candidates = []
        }
        applications = candidates.map { .init(applicationID: $0.id, company: $0.company, role: $0.role, status: $0.tracking.status, stage: $0.tracking.stage, appliedDate: $0.tracking.appliedDate) }
    }
}

struct InboxListResult: Codable, Hashable {
    let inboxID: String
    let captureSource: InboxCaptureSource
    let capturedAt: String
    let collectionStatus: InboxCollectionStatus
    let applicationID: String?
    let company: String
    let role: String
    let salaryText: String?
    let historyMatch: InboxHistoryMatch

    enum CodingKeys: String, CodingKey {
        case inboxID = "inbox_id"
        case captureSource = "capture_source"
        case capturedAt = "captured_at"
        case collectionStatus = "collection_status"
        case applicationID = "application_id"
        case company, role
        case salaryText = "salary_text"
        case historyMatch = "history_match"
    }
}

struct InboxListResponse: Codable, Hashable {
    let project: InboxProjectSummary
    let totalMatches: Int
    let returnedCount: Int
    let limit: Int
    let offset: Int
    let hasMore: Bool
    let results: [InboxListResult]

    enum CodingKeys: String, CodingKey {
        case project, limit, offset, results
        case totalMatches = "total_matches"
        case returnedCount = "returned_count"
        case hasMore = "has_more"
    }
}

struct InboxDetailResponse: Codable, Hashable {
    let project: InboxProjectSummary
    let inboxItem: JobInboxItem
    let revision: String?
    let historyMatch: InboxHistoryMatch

    enum CodingKeys: String, CodingKey {
        case project, revision
        case inboxItem = "inbox_item"
        case historyMatch = "history_match"
    }
}

enum InboxRevision {
    /// A stable, read-only content version. It is not a persisted lock.
    static func value(for item: JobInboxItem) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(item) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct InboxReadService {
    func list(project: JobProject, request: InboxListRequest, resolveHistoryMatch: ((JobInboxItem) -> InboxApplicationHistoryMatchService.Result)? = nil) -> InboxListResponse {
        let limit = min(max(request.limit ?? 20, 1), 50)
        let offset = max(request.offset ?? 0, 0)
        let matches = project.inboxItems
            .filter { item in matches(item, request: request) }
            .sorted(by: sortsBefore)
        let results = matches.dropFirst(offset).prefix(limit).map { item in
            summary(for: item, match: resolveHistoryMatch?(item) ?? InboxApplicationHistoryMatchService().match(for: item, in: project.applications))
        }

        return InboxListResponse(
            project: projectSummary(for: project),
            totalMatches: matches.count,
            returnedCount: results.count,
            limit: limit,
            offset: offset,
            hasMore: offset + results.count < matches.count,
            results: Array(results)
        )
    }

    func item(project: JobProject, id: String, resolveHistoryMatch: ((JobInboxItem) -> InboxApplicationHistoryMatchService.Result)? = nil) throws -> InboxDetailResponse {
        guard let item = project.inboxItems.first(where: { $0.id == id }) else {
            throw InboxReadError.notFound(id)
        }
        return InboxDetailResponse(
            project: projectSummary(for: project),
            inboxItem: item,
            revision: InboxRevision.value(for: item),
            historyMatch: InboxHistoryMatch(resolveHistoryMatch?(item) ?? InboxApplicationHistoryMatchService().match(for: item, in: project.applications))
        )
    }

    private func matches(_ item: JobInboxItem, request: InboxListRequest) -> Bool {
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let queryMatches = query.isEmpty
            || item.company.localizedCaseInsensitiveContains(query)
            || item.role.localizedCaseInsensitiveContains(query)
        let linked = item.applicationID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        return queryMatches
            && (request.captureSource.map { item.captureSource == $0 } ?? true)
            && (request.collectionStatus.map { item.collectionStatus == $0 } ?? true)
            && (request.linkedToApplication.map { linked == $0 } ?? true)
    }

    private func summary(for item: JobInboxItem, match: InboxApplicationHistoryMatchService.Result) -> InboxListResult {
        InboxListResult(
            inboxID: item.id,
            captureSource: item.captureSource,
            capturedAt: item.capturedAt,
            collectionStatus: item.collectionStatus,
            applicationID: item.applicationID,
            company: item.company,
            role: item.role,
            salaryText: item.salary,
            historyMatch: InboxHistoryMatch(match)
        )
    }

    private func projectSummary(for project: JobProject) -> InboxProjectSummary {
        InboxProjectSummary(projectID: ProjectIdentity.identifier(for: project.rootURL), displayName: project.displayName)
    }

    private func sortsBefore(_ lhs: JobInboxItem, _ rhs: JobInboxItem) -> Bool {
        let left = iso8601Date(lhs.capturedAt)
        let right = iso8601Date(rhs.capturedAt)
        switch (left, right) {
        case let (left?, right?) where left != right:
            return left > right
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            return lhs.id.localizedStandardCompare(rhs.id) == .orderedAscending
        }
    }

    private func iso8601Date(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        return ISO8601DateFormatter().date(from: value)
    }
}
