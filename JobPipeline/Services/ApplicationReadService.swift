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
    let status: String?
    let priority: String?
    let stage: String?
    let appliedOnly: Bool?
    let companyMatchMode: String?
    let limit: Int?
    let offset: Int?
    var minMatchScore: Int? = nil
    var maxMatchScore: Int? = nil
    var sortBy: String? = nil
    var sortOrder: String? = nil
    var eligibility: String? = nil

    enum CodingKeys: String, CodingKey {
        case query, company, status, priority, stage, limit, offset
        case appliedOnly = "applied_only"
        case companyMatchMode = "company_match_mode"
        case minMatchScore = "min_match_score"
        case maxMatchScore = "max_match_score"
        case sortBy = "sort_by"
        case sortOrder = "sort_order"
        case eligibility
    }

    init(
        query: String?,
        company: String?,
        status: String?,
        priority: String?,
        stage: String?,
        appliedOnly: Bool?,
        companyMatchMode: String? = nil,
        limit: Int?,
        offset: Int?
    ) {
        self.query = query
        self.company = company
        self.status = status
        self.priority = priority
        self.stage = stage
        self.appliedOnly = appliedOnly
        self.companyMatchMode = companyMatchMode
        self.limit = limit
        self.offset = offset
    }
}

struct ApplicationSearchResult: Codable, Hashable {
    let applicationID: String
    let company: String?
    let role: String?
    let status: String
    let stage: String?
    let priority: String
    let appliedDate: String?
    let lastUpdated: String?
    let matchType: ApplicationCompanySearchService.MatchType?
    let editDistance: Int?
    var matchScore: Int? = nil
    var scoreOrigin: String? = nil
    var eligibility: String? = nil

    enum CodingKeys: String, CodingKey {
        case applicationID = "application_id"
        case company, role, status, stage, priority
        case appliedDate = "applied_date"
        case lastUpdated = "last_updated"
        case matchType = "match_type"
        case editDistance = "edit_distance"
        case matchScore = "match_score"
        case scoreOrigin = "score_origin"
        case eligibility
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
    let events: [ApplicationEventResponse]

    enum CodingKeys: String, CodingKey {
        case applicationID = "application_id"
        case schemaVersion = "schema_version"
        case revision
        case postingOrigin = "posting_origin"
        case posting, assessment, tracking, events
    }
}

struct ApplicationEventResponse: Codable, Hashable {
    let id: String
    let applicationID: String
    let date: String
    let type: String
    let detail: String?
    let source: String
    let revision: String
    enum CodingKeys: String, CodingKey { case id, date, type, detail, source, revision; case applicationID = "application_id" }
    nonisolated init(_ event: JobEvent) {
        id = event.id; applicationID = event.applicationID; date = event.date
        type = event.type; detail = event.detail; source = event.source
        revision = EventRevision.value(for: event)
    }
}

enum EventRevision {
    nonisolated static func value(for event: JobEvent) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(event)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
    private let companySearch = ApplicationCompanySearchService()

    func search(project: JobProject, request: ApplicationSearchRequest) -> ApplicationSearchResponse {
        let limit = min(max(request.limit ?? 20, 1), 50)
        let offset = max(request.offset ?? 0, 0)
        let isSmartCompanySearch = request.companyMatchMode == "smart"
            && request.company?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let smartMatches = isSmartCompanySearch
            ? companySearch.matches(in: project.applications, query: request.company ?? "")
            : []
        let smartMatchByID = Dictionary(uniqueKeysWithValues: smartMatches.map { ($0.application.id, $0) })
        var matches: [(application: JobApplication, companyMatch: ApplicationCompanySearchService.Match?)]

        if isSmartCompanySearch {
            matches = smartMatches
                .filter { applicationMatches($0.application, request: request, ignoresCompany: true) }
                .map { ($0.application, $0) }
        } else {
            matches = project.applications
                .filter { applicationMatches($0, request: request, ignoresCompany: false) }
                .sorted(by: sortsBefore)
                .map { ($0, smartMatchByID[$0.id]) }
        }

        if request.sortBy == "match_score" {
            matches.sort { left, right in
                switch (left.application.assessment.matchScore, right.application.assessment.matchScore) {
                case let (a?, b?) where a != b: return request.sortOrder == "asc" ? a < b : a > b
                case (nil, _?): return false
                case (_?, nil): return true
                default: return left.application.id < right.application.id
                }
            }
        }
        let results = matches.dropFirst(offset).prefix(limit).map { searchResult(for: $0.application, companyMatch: $0.companyMatch) }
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
            events: events.map(ApplicationEventResponse.init)
        )
    }

    private func applicationMatches(_ application: JobApplication, request: ApplicationSearchRequest, ignoresCompany: Bool) -> Bool {
        // Keep the original, non-smart MCP contract intact: it searches the
        // existing display-company value. Smart mode gets both stored company
        // values from ApplicationCompanySearchService instead.
        let company = application.posting.company.name ?? application.posting.company.shortName
        let role = application.posting.job.title
        let queryMatches = request.query.map { query in
            contains(company, query) || contains(role, query)
        } ?? true
        return queryMatches
            && (ignoresCompany || (request.company.map { contains(company, $0) } ?? true))
            && (request.minMatchScore.map { minimum in application.assessment.matchScore.map { $0 >= minimum } ?? false } ?? true)
            && (request.maxMatchScore.map { maximum in application.assessment.matchScore.map { $0 <= maximum } ?? false } ?? true)
            && (request.eligibility.map { application.assessment.eligibility == $0 } ?? true)
            && (request.status.map { application.tracking.status == $0 } ?? true)
            && (request.priority.map { application.tracking.priority == $0 } ?? true)
            && (request.stage.map { application.tracking.stage == $0 } ?? true)
            && (!(request.appliedOnly ?? false) || nonEmpty(application.tracking.appliedDate))
    }

    private func searchResult(for application: JobApplication, companyMatch: ApplicationCompanySearchService.Match?) -> ApplicationSearchResult {
        ApplicationSearchResult(
            applicationID: application.id,
            company: application.posting.company.name ?? application.posting.company.shortName,
            role: application.posting.job.title,
            status: application.tracking.status,
            stage: application.tracking.stage,
            priority: application.tracking.priority,
            appliedDate: application.tracking.appliedDate,
            lastUpdated: application.tracking.lastUpdated,
            matchType: companyMatch?.matchType,
            editDistance: companyMatch?.editDistance,
            matchScore: application.assessment.matchScore,
            scoreOrigin: application.assessment.scoreOrigin,
            eligibility: application.assessment.eligibility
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
