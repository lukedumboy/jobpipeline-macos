import Foundation

/// Read-side failures intentionally distinguish an uninitialized context from
/// a project that cannot expose Career Context through its current storage.
enum CareerContextReadError: LocalizedError, Equatable {
    case noOpenProject
    case migrationRequired
    case notInitialized

    var errorDescription: String? {
        switch self {
        case .noOpenProject:
            "JobPipeline 当前没有打开项目。"
        case .migrationRequired:
            "当前 SQLite 项目需要完成 Career Context 数据库升级后才能读取。"
        case .notInitialized:
            "当前项目的 Career Context 尚未初始化。"
        }
    }
}

/// Full, read-only Career Context projection for MCP. The source-backed
/// profile and policy models retain stable IDs, raw descriptions, and source
/// metadata through their existing Codable definitions.
struct CareerContextReadResponse: Codable, Hashable {
    let projectID: String
    let status: String
    let initialized: Bool
    let revision: String
    let candidateProfile: CandidateProfile
    let matchingPolicy: MatchingPolicy
    let communicationPolicy: CommunicationPolicy

    enum CodingKeys: String, CodingKey {
        case projectID = "project_id"
        case status, initialized, revision
        case candidateProfile = "candidate_profile"
        case matchingPolicy = "matching_policy"
        case communicationPolicy = "communication_policy"
    }
}

struct CareerContextReadService {
    func context(
        project: JobProject,
        database: ProjectDatabase?
    ) throws -> CareerContextReadResponse {
        guard let database, try database.hasTable(named: "career_context") else {
            throw CareerContextReadError.migrationRequired
        }
        return try initializedContext(project: project)
    }

    func initializedContext(project: JobProject) throws -> CareerContextReadResponse {
        guard let snapshot = project.careerContext else {
            throw CareerContextReadError.notInitialized
        }
        return CareerContextReadResponse(
            projectID: ProjectIdentity.identifier(for: project.rootURL),
            status: "initialized",
            initialized: true,
            revision: snapshot.revision,
            candidateProfile: snapshot.profile,
            matchingPolicy: snapshot.policy,
            communicationPolicy: snapshot.communicationPolicy
        )
    }
}
