import Foundation

/// The immutable, source-of-truth posting captured from a job board.
nonisolated struct ApplicationPosting: Codable, Hashable {
    let job: PostedJob
    let company: PostedCompany
    let recruiter: PostedRecruiter
    let workplace: PostedWorkplace
    let metadata: PostingMetadata
}

nonisolated struct PostedJob: Codable, Hashable {
    let title: String?
    let salaryText: String?
    let locationText: String?
    let experienceText: String?
    let educationText: String?
    let description: String?
    let pageTags: [String]?

    enum CodingKeys: String, CodingKey {
        case title
        case salaryText = "salary_text"
        case locationText = "location_text"
        case experienceText = "experience_text"
        case educationText = "education_text"
        case description
        case pageTags = "page_tags"
    }
}

nonisolated struct PostedCompany: Codable, Hashable {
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

nonisolated struct PostedRecruiter: Codable, Hashable {
    let name: String?
    let title: String?
    let companyText: String?

    enum CodingKeys: String, CodingKey {
        case name, title
        case companyText = "company_text"
    }
}

nonisolated struct PostedWorkplace: Codable, Hashable {
    let addressText: String?

    enum CodingKeys: String, CodingKey {
        case addressText = "address_text"
    }
}

nonisolated struct PostingMetadata: Codable, Hashable {
    let sourceURL: String?
    let extractedAt: String?
    /// nil means this application was imported from legacy tracking data rather
    /// than extracted from a job-board page.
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

nonisolated struct ApplicationAssessment: Codable, Hashable {
    var notes: String?
    var matchScore: Int? = nil
    var scoreOrigin: String? = nil
    var eligibility: String? = nil
    var ratingPolicyVersion: Int? = nil

    enum CodingKeys: String, CodingKey {
        case notes, eligibility
        case matchScore = "match_score"
        case scoreOrigin = "score_origin"
        case ratingPolicyVersion = "rating_policy_version"
    }
}

nonisolated struct ApplicationTracking: Codable, Hashable {
    let status: String
    let stage: String?
    let priority: String
    let appliedDate: String?
    let lastUpdated: String?
    let nextFollowUp: String?
    let contactText: String?
    let sourceText: String?

    enum CodingKeys: String, CodingKey {
        case status, stage, priority
        case appliedDate = "applied_date"
        case lastUpdated = "last_updated"
        case nextFollowUp = "next_follow_up"
        case contactText = "contact_text"
        case sourceText = "source_text"
    }
}

nonisolated struct JobApplication: Codable, Identifiable, Hashable {
    let schemaVersion: String
    let id: String
    let postingOrigin: String
    let posting: ApplicationPosting
    let assessment: ApplicationAssessment
    let tracking: ApplicationTracking

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case id
        case postingOrigin = "posting_origin"
        case posting, assessment, tracking
    }

    // Read-only display conveniences keep Overview, Events, and Activity on the
    // same stable interface while their source values now live in v2 groups.
    var company: String { posting.company.name ?? posting.company.shortName ?? "未提供公司" }
    var role: String { posting.job.title ?? "未提供岗位" }
    var city: String? { posting.job.locationText }
    var source: String? { tracking.sourceText }
    var priority: String { tracking.priority }
    var status: String { tracking.status }
    var stage: String? { tracking.stage }
    var appliedDate: String? { tracking.appliedDate }
    var lastUpdated: String? { tracking.lastUpdated }
    var nextFollowUp: String? { tracking.nextFollowUp }
    var salary: String? { posting.job.salaryText }
    var contact: String? { tracking.contactText }
    var notes: String? { assessment.notes }
}
