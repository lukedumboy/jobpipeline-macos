import Foundation

@main
struct ApplicationSchemaV2FixtureTest {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            throw FixtureFailure("Expected the fixture project path.")
        }

        let fixture = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("JobPipeline-v2-fixture-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.copyItem(at: fixture, to: scratch)

        let loader = ProjectLoader()
        let project = try loader.load(rootURL: scratch)
        try require(project.applications.count == 3, "Expected three v2 applications.")
        try require(project.events.count == 3, "Expected three linked events.")

        let complete = try application("app_9001", in: project)
        try require(complete.posting.job.description?.contains("\n\n") == true, "JD blank lines were not preserved.")
        try require(complete.posting.recruiter.name == "张田", "Recruiter did not decode.")
        try require(complete.posting.company.financingText == nil, "Nullable company data did not decode.")

        let partial = try application("app_9002", in: project)
        try require(partial.posting.job.description == nil, "Missing JD should remain nil.")
        try require(partial.posting.metadata.status == "partial", "Partial capture status did not decode.")

        let legacyImport = try application("app_9003", in: project)
        try require(legacyImport.postingOrigin == "legacy_import", "Legacy-import fixture did not decode.")
        try require(legacyImport.posting.metadata.status == nil, "Legacy imports must not claim extraction status.")
        try require(project.events.filter { $0.applicationID == complete.id }.count == 2, "Event association changed.")

        let reader = ApplicationReadService()
        let companySearch = reader.search(project: project, request: ApplicationSearchRequest(query: "联想", company: nil, status: nil, priority: nil, stage: nil, appliedOnly: nil, limit: nil, offset: nil))
        try require(companySearch.totalMatches == 1 && companySearch.results.first?.applicationID == "app_9001", "Company query did not return the expected summary.")
        let roleSearch = reader.search(project: project, request: ApplicationSearchRequest(query: "产品", company: nil, status: "applied", priority: "high", stage: nil, appliedOnly: nil, limit: 20, offset: 0))
        try require(roleSearch.totalMatches == 1 && roleSearch.results.first?.applicationID == "app_9002", "AND filters did not return the expected role.")
        let appliedOnly = reader.search(project: project, request: ApplicationSearchRequest(query: nil, company: nil, status: nil, priority: nil, stage: nil, appliedOnly: true, limit: 1, offset: 1))
        try require(appliedOnly.totalMatches == 2 && appliedOnly.returnedCount == 1 && !appliedOnly.hasMore, "Applied-only pagination is incorrect.")
        let emptySearch = reader.search(project: project, request: ApplicationSearchRequest(query: "不存在的关键词", company: nil, status: nil, priority: nil, stage: nil, appliedOnly: nil, limit: nil, offset: nil))
        try require(emptySearch.results.isEmpty && emptySearch.totalMatches == 0, "Empty search should be a successful empty result.")
        let searchData = try JSONEncoder().encode(companySearch)
        let searchText = String(decoding: searchData, as: UTF8.self)
        try require(!searchText.contains("岗位职责：") && !searchText.contains("合成测试数据"), "Search summary leaked JD or notes.")
        let detail = try reader.application(project: project, id: "app_9001")
        try require(detail.posting.job.description?.contains("岗位职责：") == true && detail.assessment.notes == "合成测试数据", "Get application omitted complete posting or notes.")
        try require(detail.events.map(\.id) == ["evt_9002", "evt_9001"], "Get application event ordering is not stable.")
        do {
            _ = try reader.application(project: project, id: "app_9999")
            throw FixtureFailure("Missing application should return not found.")
        } catch ApplicationReadError.notFound {
            // Expected.
        }

        let companySearchApplications = [
            searchApplication(id: "app_9101", company: "华夏科技有限公司", shortName: "华夏", role: "平台工程师", lastUpdated: "2026-11-10"),
            searchApplication(id: "app_9102", company: "华夏科创有限公司", shortName: nil, role: "产品经理", lastUpdated: "2026-11-09"),
            searchApplication(id: "app_9103", company: "蓝海数据服务有限公司", shortName: "蓝海数据", role: "数据工程师", lastUpdated: "2026-11-08"),
            searchApplication(id: "app_9104", company: "华夏技术服务有限公司", shortName: "华夏", role: "售前工程师", lastUpdated: "2026-11-11"),
        ]
        let companyMatcher = ApplicationCompanySearchService()
        let shortNameMatches = companyMatcher.matches(in: companySearchApplications, query: "华夏")
        try require(shortNameMatches.map(\.id) == ["app_9104", "app_9101", "app_9102"], "Short-name matching or stable relevance ordering is incorrect.")
        try require(shortNameMatches.first?.matchedCompanyText == "华夏", "The saved short name was not retained as the matched value.")
        try require(companyMatcher.matches(in: companySearchApplications, query: "华夏科技有限公司").first?.matchType == .exact, "Complete company-name exact matching failed.")
        try require(!companyMatcher.matches(in: companySearchApplications, query: "华").isEmpty, "One-character substring matching regressed.")
        try require(companyMatcher.matches(in: companySearchApplications, query: "夏科").first?.id == "app_9101", "Partial company keyword did not use normalized company candidates.")
        try require(companyMatcher.matches(in: companySearchApplications, query: "华厦").isEmpty, "Two-character queries must not receive broad fuzzy matches.")
        let oneCharacterOCR = companyMatcher.matches(in: companySearchApplications, query: "华夏科枝")
        try require(oneCharacterOCR.first?.id == "app_9101" && oneCharacterOCR.first?.matchType == .fuzzy && oneCharacterOCR.first?.editDistance == 1, "One-character OCR fuzzy matching failed.")
        let twoCharacterOCR = companyMatcher.matches(in: companySearchApplications, query: "蓝海數据服雾有限公司")
        try require(twoCharacterOCR.first?.id == "app_9103" && twoCharacterOCR.first?.editDistance == 2, "Two-character OCR fuzzy matching failed.")
        let legalSuffixMatches = companyMatcher.matches(in: companySearchApplications, query: "有限公司")
        try require(!legalSuffixMatches.isEmpty && legalSuffixMatches.allSatisfy { $0.score < 200 }, "Legal-suffix-only matches were not downgraded.")

        let smartProject = JobProject(rootURL: scratch, applications: companySearchApplications, events: [])
        let smartSearch = reader.search(project: smartProject, request: ApplicationSearchRequest(query: nil, company: "华夏科枝", status: nil, priority: nil, stage: nil, appliedOnly: nil, companyMatchMode: "smart", limit: 1, offset: 0))
        try require(smartSearch.totalMatches >= 1 && smartSearch.results.first?.applicationID == "app_9101" && smartSearch.results.first?.matchType == .fuzzy && smartSearch.results.first?.editDistance == 1, "MCP smart company mode did not reuse the company matcher.")
        let smartFirstPage = reader.search(project: smartProject, request: ApplicationSearchRequest(query: nil, company: "华夏", status: nil, priority: nil, stage: nil, appliedOnly: nil, companyMatchMode: "smart", limit: 1, offset: 0))
        let smartSecondPage = reader.search(project: smartProject, request: ApplicationSearchRequest(query: nil, company: "华夏", status: nil, priority: nil, stage: nil, appliedOnly: nil, companyMatchMode: "smart", limit: 1, offset: 1))
        try require(smartFirstPage.results.first?.applicationID == shortNameMatches[0].id && smartSecondPage.results.first?.applicationID == shortNameMatches[1].id && smartFirstPage.hasMore, "MCP smart pagination did not preserve the shared relevance ordering.")
        let compatibleSearch = reader.search(project: smartProject, request: ApplicationSearchRequest(query: nil, company: "华夏", status: nil, priority: nil, stage: nil, appliedOnly: nil, limit: nil, offset: nil))
        try require(compatibleSearch.totalMatches == 3 && compatibleSearch.results.allSatisfy { $0.matchType == nil && $0.editDistance == nil }, "The default MCP company search behavior changed.")

        try verifyScoreSearch(template: complete, rootURL: scratch)
        print("Application Schema v2 fixture and search tests passed")
    }

    private static func verifyScoreSearch(template: JobApplication, rootURL: URL) throws {
        let template = try JSONSerialization.jsonObject(with: JSONEncoder().encode(template)) as! [String: Any]
        let samples: [(String, Int?, String?)] = [("app_1001", 0, "eligible"), ("app_1002", 95, "excluded"), ("app_1003", 80, "eligible"), ("app_1004", nil, nil), ("app_1005", 80, "eligible")]
        let applications = try samples.map { id, score, eligibility in
            var object = template
            object["id"] = id
            var assessment = object["assessment"] as! [String: Any]
            assessment["match_score"] = score ?? NSNull()
            assessment["score_origin"] = score == nil ? NSNull() : "evaluated"
            assessment["eligibility"] = eligibility ?? NSNull()
            object["assessment"] = assessment
            return try JSONDecoder().decode(JobApplication.self, from: JSONSerialization.data(withJSONObject: object))
        }
        let project = JobProject(rootURL: rootURL, applications: applications, events: [])
        let service = ApplicationReadService()
        var request = ApplicationSearchRequest(query: nil, company: nil, status: nil, priority: nil, stage: nil, appliedOnly: nil, limit: 2, offset: 0)
        request.sortBy = "match_score"; request.sortOrder = "asc"
        let first = service.search(project: project, request: request)
        precondition(first.results.map(\.applicationID) == ["app_1001", "app_1003"] && first.totalMatches == 5)
        var secondRequest = ApplicationSearchRequest(query: nil, company: nil, status: nil, priority: nil, stage: nil, appliedOnly: nil, limit: 2, offset: 2)
        secondRequest.sortBy = "match_score"; secondRequest.sortOrder = "asc"
        let second = service.search(project: project, request: secondRequest)
        precondition(second.results.map(\.applicationID) == ["app_1005", "app_1002"])
        request = ApplicationSearchRequest(query: nil, company: nil, status: nil, priority: nil, stage: nil, appliedOnly: nil, limit: 20, offset: 0)
        request.sortBy = "match_score"; request.sortOrder = "asc"; request.minMatchScore = 0; request.maxMatchScore = 80; request.eligibility = "eligible"
        let filtered = service.search(project: project, request: request)
        precondition(filtered.results.map(\.applicationID) == ["app_1001", "app_1003", "app_1005"])
        request.sortOrder = "desc"
        precondition(service.search(project: project, request: request).results.map(\.applicationID) == ["app_1003", "app_1005", "app_1001"])
    }

    private static func application(_ id: String, in project: JobProject) throws -> JobApplication {
        guard let application = project.applications.first(where: { $0.id == id }) else {
            throw FixtureFailure("Missing application \(id).")
        }
        return application
    }

    private static func searchApplication(id: String, company: String, shortName: String?, role: String, lastUpdated: String) -> JobApplication {
        JobApplication(
            schemaVersion: "2.0",
            id: id,
            postingOrigin: "fixture",
            posting: ApplicationPosting(
                job: PostedJob(title: role, salaryText: nil, locationText: nil, experienceText: nil, educationText: nil, description: nil, pageTags: nil),
                company: PostedCompany(name: company, shortName: shortName, sizeText: nil, industryText: nil, financingText: nil),
                recruiter: PostedRecruiter(name: nil, title: nil, companyText: nil),
                workplace: PostedWorkplace(addressText: nil),
                metadata: PostingMetadata(sourceURL: nil, extractedAt: nil, status: nil, schemaVersion: nil, missingFields: [], errors: [])
            ),
            assessment: ApplicationAssessment(notes: nil),
            tracking: ApplicationTracking(status: "active", stage: nil, priority: "medium", appliedDate: nil, lastUpdated: lastUpdated, nextFollowUp: nil, contactText: nil, sourceText: nil)
        )
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw FixtureFailure(message) }
    }
}

private struct FixtureFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
