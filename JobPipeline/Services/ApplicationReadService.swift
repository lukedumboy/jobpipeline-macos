import Foundation
import CryptoKit

enum ApplicationReadError: LocalizedError, Equatable {
    case noOpenProject
    case notFound(String)

    var errorDescription: String? {
        switch self {
        case .noOpenProject:
            return "JobPipeline 当前没有打开可读取的项目。"
        case let .notFound(applicationID):
            return "未找到岗位记录：\(applicationID)。"
        }
    }
}

/// Request payload for the deliberately small, non-full-text MCP search API.
struct ApplicationSearchRequest: Codable, Hashable {
    let query: String?
    let company: String?
    let rating: String?
    let status: String?
    let priority: String?
    let stage: String?
    let appliedOnly: Bool?
    let limit: Int?
    let offset: Int?

    enum CodingKeys: String, CodingKey {
        case query, company, rating, status, priority, stage, limit, offset
        case appliedOnly = "applied_only"
    }
}

struct ApplicationSearchResult: Codable, Hashable {
    let applicationID: String
    let company: String?
    let role: String?
    let rating: String?
    let status: String
    let stage: String?
    let priority: String
    let appliedDate: String?
    let lastUpdated: String?

    enum CodingKeys: String, CodingKey {
        case applicationID = "application_id"
        case company, role, rating, status, stage, priority
        case appliedDate = "applied_date"
        case lastUpdated = "last_updated"
    }
}

struct ApplicationSearchResponse: Codable, Hashable {
    let totalMatches: Int
    let returnedCount: Int
    let limit: Int
    let offset: Int
    let hasMore: Bool
    let results: [ApplicationSearchResult]

    enum CodingKeys: String, CodingKey {
        case totalMatches = "total_matches"
        case returnedCount = "returned_count"
        case limit, offset, results
        case hasMore = "has_more"
    }
}

/// Full Schema v2 projection for one explicitly selected application.
struct ApplicationDetailResponse: Codable, Hashable {
    let applicationID: String
    let schemaVersion: String
    let revision: String
    let postingOrigin: String
    let posting: ApplicationPosting
    let assessment: ApplicationAssessment
    let tracking: ApplicationTracking
    let events: [JobEvent]

    enum CodingKeys: String, CodingKey {
        case applicationID = "application_id"
        case schemaVersion = "schema_version"
        case revision
        case postingOrigin = "posting_origin"
        case posting, assessment, tracking, events
    }
}

enum ApplicationRevision {
    static func value(for application: JobApplication) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(application)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct ApplicationReadService {
    func search(project: JobProject, request: ApplicationSearchRequest) -> ApplicationSearchResponse {
        let limit = min(max(request.limit ?? 20, 1), 50)
        let offset = max(request.offset ?? 0, 0)
        let matches = project.applications
            .filter { applicationMatches($0, request: request) }
            .sorted(by: sortsBefore)
        let results = matches.dropFirst(offset).prefix(limit).map { searchResult(for: $0) }
        return ApplicationSearchResponse(
            totalMatches: matches.count,
            returnedCount: results.count,
            limit: limit,
            offset: offset,
            hasMore: offset + results.count < matches.count,
            results: Array(results)
        )
    }

    func application(project: JobProject, id: String) throws -> ApplicationDetailResponse {
        guard let application = project.applications.first(where: { $0.id == id }) else {
            throw ApplicationReadError.notFound(id)
        }
        let events = project.events
            .filter { $0.applicationID == id }
            .sorted(by: eventSortsBefore)
        return ApplicationDetailResponse(
            applicationID: application.id,
            schemaVersion: application.schemaVersion,
            revision: ApplicationRevision.value(for: application),
            postingOrigin: application.postingOrigin,
            posting: application.posting,
            assessment: application.assessment,
            tracking: application.tracking,
            events: events
        )
    }

    private func applicationMatches(_ application: JobApplication, request: ApplicationSearchRequest) -> Bool {
        let company = application.posting.company.name ?? application.posting.company.shortName
        let role = application.posting.job.title
        let queryMatches = request.query.map { query in
            contains(company, query) || contains(role, query)
        } ?? true
        return queryMatches
            && (request.company.map { contains(company, $0) } ?? true)
            && (request.rating.map { application.assessment.rating == $0 } ?? true)
            && (request.status.map { application.tracking.status == $0 } ?? true)
            && (request.priority.map { application.tracking.priority == $0 } ?? true)
            && (request.stage.map { application.tracking.stage == $0 } ?? true)
            && (!(request.appliedOnly ?? false) || nonEmpty(application.tracking.appliedDate))
    }

    private func searchResult(for application: JobApplication) -> ApplicationSearchResult {
        ApplicationSearchResult(
            applicationID: application.id,
            company: application.posting.company.name ?? application.posting.company.shortName,
            role: application.posting.job.title,
            rating: application.assessment.rating,
            status: application.tracking.status,
            stage: application.tracking.stage,
            priority: application.tracking.priority,
            appliedDate: application.tracking.appliedDate,
            lastUpdated: application.tracking.lastUpdated
        )
    }

    private func contains(_ value: String?, _ query: String) -> Bool {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        return value?.localizedCaseInsensitiveContains(query) ?? false
    }

    private func nonEmpty(_ value: String?) -> Bool {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private func sortsBefore(_ lhs: JobApplication, _ rhs: JobApplication) -> Bool {
        let left = DateOnly.date(from: lhs.tracking.lastUpdated ?? "")
        let right = DateOnly.date(from: rhs.tracking.lastUpdated ?? "")
        switch (left, right) {
        case let (left?, right?) where left != right: return left > right
        case (_?, nil): return true
        case (nil, _?): return false
        default: return lhs.id.localizedStandardCompare(rhs.id) == .orderedDescending
        }
    }

    private func eventSortsBefore(_ lhs: JobEvent, _ rhs: JobEvent) -> Bool {
        if lhs.date != rhs.date { return lhs.date > rhs.date }
        return lhs.id.localizedStandardCompare(rhs.id) == .orderedDescending
    }
}
