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
        let companySearch = reader.search(project: project, request: ApplicationSearchRequest(query: "联想", company: nil, rating: nil, status: nil, priority: nil, stage: nil, appliedOnly: nil, limit: nil, offset: nil))
        try require(companySearch.totalMatches == 1 && companySearch.results.first?.applicationID == "app_9001", "Company query did not return the expected summary.")
        let roleSearch = reader.search(project: project, request: ApplicationSearchRequest(query: "产品", company: nil, rating: "A-", status: "applied", priority: "high", stage: nil, appliedOnly: nil, limit: 20, offset: 0))
        try require(roleSearch.totalMatches == 1 && roleSearch.results.first?.applicationID == "app_9002", "AND filters did not return the expected role.")
        let appliedOnly = reader.search(project: project, request: ApplicationSearchRequest(query: nil, company: nil, rating: nil, status: nil, priority: nil, stage: nil, appliedOnly: true, limit: 1, offset: 1))
        try require(appliedOnly.totalMatches == 2 && appliedOnly.returnedCount == 1 && !appliedOnly.hasMore, "Applied-only pagination is incorrect.")
        let emptySearch = reader.search(project: project, request: ApplicationSearchRequest(query: "不存在的关键词", company: nil, rating: nil, status: nil, priority: nil, stage: nil, appliedOnly: nil, limit: nil, offset: nil))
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

        let beforePosting = complete.posting
        var draft = ApplicationDraft(application: complete)
        draft.rating = "A"
        draft.notes = "Updated only in the fixture."
        draft.status = "offer"
        draft.contactText = "测试联系人"
        let writer = ProjectWriter(now: { Date(timeIntervalSince1970: 1_795_795_200) })
        try writer.save(draft: draft, rootURL: scratch)

        let updated = try application("app_9001", in: loader.load(rootURL: scratch))
        try require(updated.posting == beforePosting, "Saving assessment/tracking changed posting data.")
        try require(updated.assessment.rating == "A" && updated.assessment.notes == "Updated only in the fixture.", "Assessment changes were not persisted.")
        try require(updated.tracking.status == "offer" && updated.tracking.contactText == "测试联系人", "Tracking changes were not persisted.")
        try require(updated.lastUpdated == "2026-11-28", "Last-updated value was not refreshed.")

        do {
            try writer.save(draft: draft, rootURL: scratch)
            throw FixtureFailure("Expected stale-draft protection to reject a second save.")
        } catch ProjectWriteError.staleApplication {
            // Expected: concurrent/external update protection is still active.
        }

        let eventBeforeDeletion = try application("app_9003", in: loader.load(rootURL: scratch))
        try writer.save(draft: ApplicationDraft(application: eventBeforeDeletion), deletingEventIDs: ["evt_9003"], rootURL: scratch)
        let afterDeletion = try loader.load(rootURL: scratch)
        try require(!afterDeletion.events.contains(where: { $0.id == "evt_9003" }), "Event deletion was not persisted.")

        let creation = ApplicationCreationRequest(
            posting: ApplicationPosting(
                job: PostedJob(title: "MCP 创建测试岗位", salaryText: nil, locationText: "上海", experienceText: nil, educationText: nil, description: "第一段\n\n第二段", pageTags: nil),
                company: PostedCompany(name: "测试公司", shortName: "测试", sizeText: nil, industryText: nil, financingText: nil),
                recruiter: PostedRecruiter(name: nil, title: nil, companyText: nil),
                workplace: PostedWorkplace(addressText: nil),
                metadata: PostingMetadata(sourceURL: "https://www.zhipin.com/job_detail/mcp-fixture.html?sid=discard", extractedAt: "2026-11-28T10:00:00Z", status: "partial", schemaVersion: "1.0", missingFields: ["job.salary_text"], errors: [])
            ),
            assessment: ApplicationAssessment(rating: "A-", notes: "原样保留的 MCP 备注。"),
            tracking: ApplicationCreationTracking(status: "applied", stage: "greeting", priority: "medium", appliedDate: "2026-11-28", nextFollowUp: nil, contactText: nil, sourceText: "BOSS"),
            event: ApplicationCreationEvent(date: "2026-11-28", type: "applied", detail: "已发送首次问候", source: "chatgpt")
        )
        let created = try writer.create(request: creation, rootURL: scratch)
        try require(created.created && created.eventID != nil, "MCP creation did not create both application and event.")
        let createdProject = try loader.load(rootURL: scratch)
        let createdApplication = try application(created.applicationID, in: createdProject)
        try require(createdApplication.posting.job.description == "第一段\n\n第二段", "MCP creation altered JD whitespace.")
        try require(createdApplication.assessment.notes == "原样保留的 MCP 备注。", "MCP creation altered assessment notes.")
        try require(createdProject.events.contains(where: { $0.id == created.eventID && $0.applicationID == created.applicationID }), "MCP event association was not persisted.")
        let duplicate = try writer.create(request: creation, rootURL: scratch)
        try require(!duplicate.created && duplicate.applicationID == created.applicationID, "Idempotent duplicate was not detected by normalized BOSS URL.")
        let afterDuplicate = try loader.load(rootURL: scratch)
        try require(afterDuplicate.applications.count == createdProject.applications.count, "Duplicate creation added an application.")

        let beforeUpdate = try application("app_9002", in: afterDuplicate)
        let beforeRevision = ApplicationRevision.value(for: beforeUpdate)
        let update = ApplicationUpdateRequest(applicationID: "app_9002", operations: [
            ApplicationUpdateOperation(path: "posting.job.description", value: .string("完整 JD\n\n保持空行")),
            ApplicationUpdateOperation(path: "assessment.notes", value: .string("更新备注")),
            ApplicationUpdateOperation(path: "tracking.stage", value: .string("interview")),
        ], postingMode: "fill_missing", expectedRevision: beforeRevision, event: ApplicationCreationEvent(date: "2026-11-28", type: "interview", detail: "已确认面试", source: "chatgpt"))
        let updateOutcome = try writer.update(request: update, rootURL: scratch)
        try require(updateOutcome.updated && updateOutcome.eventID != nil && updateOutcome.changedFields.count == 3, "MCP update did not persist the expected fields and event.")
        let updatedByMCP = try application("app_9002", in: loader.load(rootURL: scratch))
        try require(updatedByMCP.posting.job.description == "完整 JD\n\n保持空行" && updatedByMCP.assessment.notes == "更新备注" && updatedByMCP.tracking.stage == "interview", "MCP update changed the wrong fields.")
        let afterRevision = ApplicationRevision.value(for: updatedByMCP)
        let noChange = try writer.update(request: ApplicationUpdateRequest(applicationID: "app_9002", operations: [ApplicationUpdateOperation(path: "posting.job.description", value: .string("不同 JD"))], postingMode: "fill_missing", expectedRevision: afterRevision, event: nil), rootURL: scratch)
        try require(!noChange.updated, "fill_missing should not overwrite an existing JD.")
        do {
            _ = try writer.update(request: ApplicationUpdateRequest(applicationID: "app_9002", operations: [ApplicationUpdateOperation(path: "tracking.applied_date", value: .string("2026-11-28"))], postingMode: "replace_provided", expectedRevision: afterRevision, event: nil), rootURL: scratch)
            throw FixtureFailure("Expected first applied date to require an event.")
        } catch ProjectWriteError.invalidData { }
        do {
            _ = try writer.update(request: ApplicationUpdateRequest(applicationID: "app_9002", operations: [ApplicationUpdateOperation(path: "tracking.priority", value: .string("high"))], postingMode: "replace_provided", expectedRevision: beforeRevision, event: nil), rootURL: scratch)
            throw FixtureFailure("Expected stale revision protection.")
        } catch ProjectWriteError.staleApplication { }
        let appliedDateRevision = ApplicationRevision.value(for: try application("app_9001", in: loader.load(rootURL: scratch)))
        do {
            _ = try writer.update(request: ApplicationUpdateRequest(applicationID: "app_9001", operations: [ApplicationUpdateOperation(path: "tracking.applied_date", value: .string("2026-11-29"))], postingMode: "replace_provided", expectedRevision: appliedDateRevision, event: nil), rootURL: scratch)
            throw FixtureFailure("Expected existing applied date to be immutable for MCP updates.")
        } catch ProjectWriteError.invalidData { }
        print("Application Schema v2 fixture tests passed")
    }

    private static func application(_ id: String, in project: JobProject) throws -> JobApplication {
        guard let application = project.applications.first(where: { $0.id == id }) else {
            throw FixtureFailure("Missing application \(id).")
        }
        return application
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
