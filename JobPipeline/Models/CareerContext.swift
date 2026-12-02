import Foundation

/// Date values retain their source precision so an inferred day is never
/// manufactured from a year- or month-only career record.
nonisolated enum CareerDatePrecision: String, Codable, Hashable {
    case day
    case month
    case year
    case unknown
}

nonisolated struct CareerDateValue: Codable, Hashable {
    let value: String
    let precision: CareerDatePrecision
}

nonisolated struct CareerSourceMetadata: Codable, Hashable {
    let source: String
    let observedAt: String?
    let datePrecision: CareerDatePrecision?
}

nonisolated struct CandidateProfileBasics: Codable, Hashable {
    let fullName: String?
    let location: String?
    let currentTitle: String?

    enum CodingKeys: String, CodingKey {
        case fullName = "full_name"
        case location
        case currentTitle = "current_title"
    }

    static let empty = CandidateProfileBasics(fullName: nil, location: nil, currentTitle: nil)
}

/// A stable-ID item used for education, employment, projects, skills, and
/// language records. `attributes` holds sourced, type-specific detail without
/// inventing a second schema for every resume section.
nonisolated struct CandidateProfileEntry: Codable, Hashable, Identifiable {
    let id: String
    let title: String?
    let organization: String?
    let description: String?
    let startDate: CareerDateValue?
    let endDate: CareerDateValue?
    let source: CareerSourceMetadata
    let attributes: [String: String]?

    enum CodingKeys: String, CodingKey {
        case id, title, organization, description
        case startDate = "start_date"
        case endDate = "end_date"
        case source, attributes
    }
}

nonisolated struct CandidateProfile: Codable, Hashable {
    let basics: CandidateProfileBasics
    let education: [CandidateProfileEntry]
    let workExperience: [CandidateProfileEntry]
    let projects: [CandidateProfileEntry]
    let skills: [CandidateProfileEntry]
    let languages: [CandidateProfileEntry]
    let careerSummary: String?

    enum CodingKeys: String, CodingKey {
        case basics, education, projects, skills, languages
        case workExperience = "work_experience"
        case careerSummary = "career_summary"
    }

    static let empty = CandidateProfile(
        basics: .empty,
        education: [],
        workExperience: [],
        projects: [],
        skills: [],
        languages: [],
        careerSummary: nil
    )
}

nonisolated struct CareerRatingCriterion: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let description: String?
    let weight: Int?
    let source: CareerSourceMetadata
}

nonisolated struct MatchingPolicy: Codable, Hashable {
    struct AutoTriage: Codable, Hashable {
        let enabled: Bool
        let dismissBelowScore: Int

        enum CodingKeys: String, CodingKey {
            case enabled
            case dismissBelowScore = "dismiss_below_score"
        }

        static let defaults = Self(enabled: false, dismissBelowScore: 70)
    }

    let targetLocations: [String]
    let targetRoles: [String]
    let salaryExpectation: String?
    let hardConstraints: [String]
    let preferences: [String]
    let ratingCriteria: [CareerRatingCriterion]
    let autoTriage: AutoTriage

    enum CodingKeys: String, CodingKey {
        case targetLocations = "target_locations"
        case targetRoles = "target_roles"
        case salaryExpectation = "salary_expectation"
        case hardConstraints = "hard_constraints"
        case preferences
        case ratingCriteria = "rating_criteria"
        case autoTriage = "auto_triage"
    }

    init(targetLocations: [String], targetRoles: [String], salaryExpectation: String?, hardConstraints: [String],
         preferences: [String], ratingCriteria: [CareerRatingCriterion], autoTriage: AutoTriage = .defaults) {
        self.targetLocations = targetLocations
        self.targetRoles = targetRoles
        self.salaryExpectation = salaryExpectation
        self.hardConstraints = hardConstraints
        self.preferences = preferences
        self.ratingCriteria = ratingCriteria
        self.autoTriage = autoTriage
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        targetLocations = try container.decode([String].self, forKey: .targetLocations)
        targetRoles = try container.decode([String].self, forKey: .targetRoles)
        salaryExpectation = try container.decodeIfPresent(String.self, forKey: .salaryExpectation)
        hardConstraints = try container.decode([String].self, forKey: .hardConstraints)
        preferences = try container.decode([String].self, forKey: .preferences)
        ratingCriteria = try container.decode([CareerRatingCriterion].self, forKey: .ratingCriteria)
        autoTriage = container.contains(.autoTriage) ? try container.decode(AutoTriage.self, forKey: .autoTriage) : .defaults
    }

    static let legacyFingerprintKey = CodingUserInfoKey(rawValue: "JobPipeline.legacyCareerPolicyFingerprint")!

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(targetLocations, forKey: .targetLocations)
        try container.encode(targetRoles, forKey: .targetRoles)
        try container.encodeIfPresent(salaryExpectation, forKey: .salaryExpectation)
        try container.encode(hardConstraints, forKey: .hardConstraints)
        try container.encode(preferences, forKey: .preferences)
        try container.encode(ratingCriteria, forKey: .ratingCriteria)
        if autoTriage != .defaults || encoder.userInfo[Self.legacyFingerprintKey] as? Bool != true {
            try container.encode(autoTriage, forKey: .autoTriage)
        }
    }

    static let empty = MatchingPolicy(
        targetLocations: [], targetRoles: [], salaryExpectation: nil,
        hardConstraints: [], preferences: [], ratingCriteria: []
    )
}

nonisolated struct CommunicationPolicy: Codable, Hashable {
    nonisolated struct General: Codable, Hashable {
        let objective: String
        let guidelines: [String]
        let constraints: [String]
    }

    nonisolated struct InitialOutreach: Codable, Hashable {
        let style: String
        let mentionPersonalProjectNames: Bool
        let guidelines: [String]

        enum CodingKeys: String, CodingKey {
            case style, guidelines
            case mentionPersonalProjectNames = "mention_personal_project_names"
        }
    }

    nonisolated struct Scenarios: Codable, Hashable {
        let initialOutreach: InitialOutreach

        enum CodingKeys: String, CodingKey {
            case initialOutreach = "initial_outreach"
        }
    }

    nonisolated struct ChannelOverride: Codable, Hashable {
        nonisolated struct Outreach: Codable, Hashable {
            let maxChars: Int
            let defaultSalutation: String

            enum CodingKeys: String, CodingKey {
                case maxChars = "max_chars"
                case defaultSalutation = "default_salutation"
            }
        }

        let initialOutreach: Outreach

        enum CodingKeys: String, CodingKey {
            case initialOutreach = "initial_outreach"
        }
    }

    let schemaVersion: Int
    let general: General
    let scenarios: Scenarios
    var channelOverrides: [String: ChannelOverride]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case general, scenarios
        case channelOverrides = "channel_overrides"
    }

    static let defaults = Self(
        schemaVersion: 1,
        general: .init(
            objective: "communicate_relevant_capabilities",
            guidelines: [
                "基于真实经历和岗位需求提炼能力匹配项",
                "优先展示相关能力、实际职责和可验证成果",
                "将个人项目转化为容易理解的技术能力",
                "区分正式工作经历与个人开发实践"
            ],
            constraints: ["no_fabricated_experience", "no_exaggerated_claims", "no_unverified_outcomes"]
        ),
        scenarios: .init(initialOutreach: .init(
            style: "concise_practical",
            mentionPersonalProjectNames: false,
            guidelines: ["快速表达候选人与岗位的核心匹配项", "降低首次沟通的阅读成本"]
        )),
        channelOverrides: ["boss": .init(initialOutreach: .init(maxChars: 180, defaultSalutation: "您好"))]
    )
}

nonisolated struct CareerContextSnapshot: Codable, Hashable {
    // Repository outcomes opt in. Existing Bridge encoders retain their wire shape.
    static let persistCommunicationPolicy = CodingUserInfoKey(rawValue: "persistCareerCommunicationPolicy")!

    let revision: String
    let profile: CandidateProfile
    let policy: MatchingPolicy
    let communicationPolicy: CommunicationPolicy
    let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case revision, profile, policy
        case communicationPolicy = "communication_policy"
        case updatedAt = "updated_at"
    }

    init(revision: String, profile: CandidateProfile, policy: MatchingPolicy, communicationPolicy: CommunicationPolicy = .defaults, updatedAt: String) {
        self.revision = revision
        self.profile = profile
        self.policy = policy
        self.communicationPolicy = communicationPolicy
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            revision: try container.decode(String.self, forKey: .revision),
            profile: try container.decode(CandidateProfile.self, forKey: .profile),
            policy: try container.decode(MatchingPolicy.self, forKey: .policy),
            communicationPolicy: try container.decodeIfPresent(CommunicationPolicy.self, forKey: .communicationPolicy) ?? .defaults,
            updatedAt: try container.decode(String.self, forKey: .updatedAt)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(revision, forKey: .revision)
        try container.encode(profile, forKey: .profile)
        try container.encode(policy, forKey: .policy)
        if encoder.userInfo[Self.persistCommunicationPolicy] as? Bool == true {
            try container.encode(communicationPolicy, forKey: .communicationPolicy)
        }
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

nonisolated enum CareerEventType: String, Codable, Hashable {
    case initialized
    case patched
    case entryDeleted = "entry_deleted"
}

nonisolated enum CareerContextWriteActor: String, Codable, Hashable {
    case user
    case ai
}

nonisolated struct CareerEvent: Codable, Hashable, Identifiable {
    let id: String
    let revision: String
    let type: CareerEventType
    let actor: CareerContextWriteActor
    let occurredAt: String
    let changedPaths: [String]

    enum CodingKeys: String, CodingKey {
        case id, revision, type, actor
        case occurredAt = "occurred_at"
        case changedPaths = "changed_paths"
    }
}

nonisolated enum CareerContextPatchValue: Codable, Hashable {
    case string(String)
    case strings([String])
    case entries([CandidateProfileEntry])
    case criteria([CareerRatingCriterion])
    case boolean(Bool)
    case integer(Int)
    case null

    private enum CodingKeys: String, CodingKey { case type, string, strings, entries, criteria, boolean, integer }
    private enum Kind: String, Codable { case string, strings, entries, criteria, boolean, integer, null }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .string: self = .string(try container.decode(String.self, forKey: .string))
        case .strings: self = .strings(try container.decode([String].self, forKey: .strings))
        case .entries: self = .entries(try container.decode([CandidateProfileEntry].self, forKey: .entries))
        case .criteria: self = .criteria(try container.decode([CareerRatingCriterion].self, forKey: .criteria))
        case .boolean: self = .boolean(try container.decode(Bool.self, forKey: .boolean))
        case .integer: self = .integer(try container.decode(Int.self, forKey: .integer))
        case .null: self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .string(value):
            try container.encode(Kind.string, forKey: .type); try container.encode(value, forKey: .string)
        case let .strings(value):
            try container.encode(Kind.strings, forKey: .type); try container.encode(value, forKey: .strings)
        case let .entries(value):
            try container.encode(Kind.entries, forKey: .type); try container.encode(value, forKey: .entries)
        case let .criteria(value):
            try container.encode(Kind.criteria, forKey: .type); try container.encode(value, forKey: .criteria)
        case let .boolean(value):
            try container.encode(Kind.boolean, forKey: .type); try container.encode(value, forKey: .boolean)
        case let .integer(value):
            try container.encode(Kind.integer, forKey: .type); try container.encode(value, forKey: .integer)
        case .null:
            try container.encode(Kind.null, forKey: .type)
        }
    }
}

nonisolated struct CareerContextPatchOperation: Codable, Hashable {
    let path: String
    let value: CareerContextPatchValue
}

nonisolated enum CareerProfileCollection: String, Codable, CaseIterable, Hashable {
    case education
    case workExperience = "work_experience"
    case projects
    case skills
    case languages
}

nonisolated struct CareerContextEntryDeletion: Codable, Hashable {
    let collection: CareerProfileCollection
    let entryID: String

    enum CodingKeys: String, CodingKey {
        case collection
        case entryID = "entry_id"
    }
}

nonisolated enum CareerPolicyAuthorization: String, Codable, Hashable {
    case none
    case explicitUserApproval = "explicit_user_approval"
}

/// Incremental, caller-attributed write request. Salary expectations, hard
/// constraints, Auto-Triage enablement and threshold changes require explicit approval.
nonisolated struct CareerContextPatchRequest: Codable, Hashable {
    let expectedRevision: String
    let idempotencyKey: String
    let actor: CareerContextWriteActor
    let policyAuthorization: CareerPolicyAuthorization
    let profileOperations: [CareerContextPatchOperation]
    let policyOperations: [CareerContextPatchOperation]
    let entryDeletions: [CareerContextEntryDeletion]
    var changeReason: String? = nil

    enum CodingKeys: String, CodingKey {
        case expectedRevision = "expected_revision"
        case idempotencyKey = "idempotency_key"
        case actor
        case policyAuthorization = "policy_authorization"
        case profileOperations = "profile_operations"
        case policyOperations = "policy_operations"
        case entryDeletions = "entry_deletions"
        case changeReason = "change_reason"
    }
}

nonisolated struct CareerContextPatchOutcome: Codable, Hashable {
    let snapshot: CareerContextSnapshot
    let eventID: String
    let idempotentReplay: Bool

    enum CodingKeys: String, CodingKey {
        case snapshot
        case eventID = "event_id"
        case idempotentReplay = "idempotent_replay"
    }
}

/// Explicit first-write request. It carries the project identity for the
/// ProjectStore boundary; the repository fingerprints the full request so a
/// retry remains safe across process restarts.
nonisolated struct CareerContextInitializationRequest: Codable, Hashable {
    let expectedProjectID: String
    let candidateProfile: CandidateProfile
    let matchingPolicy: MatchingPolicy
    let idempotencyKey: String
    let actor: CareerContextWriteActor
    let changeReason: String
    let policyAuthorization: CareerPolicyAuthorization

    enum CodingKeys: String, CodingKey {
        case expectedProjectID = "expected_project_id"
        case candidateProfile = "candidate_profile"
        case matchingPolicy = "matching_policy"
        case idempotencyKey = "idempotency_key"
        case actor
        case changeReason = "change_reason"
        case policyAuthorization = "policy_authorization"
    }
}

nonisolated struct CareerContextInitializationOutcome: Codable, Hashable {
    let snapshot: CareerContextSnapshot
    let eventID: String
    let idempotentReplay: Bool

    enum CodingKeys: String, CodingKey {
        case snapshot
        case eventID = "event_id"
        case idempotentReplay = "idempotent_replay"
    }
}
