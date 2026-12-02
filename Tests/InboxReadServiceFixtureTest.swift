import Foundation

@main
struct InboxReadServiceFixtureTest {
    static func main() throws {
        let first = inboxItem(
            id: "inbox_0001",
            source: .safariDOM,
            capturedAt: "2026-11-20T03:46:32Z",
            status: .collected,
            applicationID: nil,
            company: "示例科技",
            role: "平台工程师",
            salary: "20-30K",
            description: "完整原始 JD", sourceURL: "https://www.zhipin.com/job_detail/AbC-123.html?sid=fixture"
        )
        let second = inboxItem(
            id: "inbox_0002",
            source: .iPhoneOCR,
            capturedAt: "2026-11-20T03:46:32.123Z",
            status: .reviewed,
            applicationID: "app_9001",
            company: "第二公司",
            role: "产品经理",
            salary: nil,
            description: "另一份完整原始 JD"
        )
        let project = JobProject(
            rootURL: URL(fileURLWithPath: "/private/tmp/JobPipeline-InboxReadFixture", isDirectory: true),
            applications: [],
            events: [],
            inboxItems: [first, second]
        )
        let reader = InboxReadService()

        let firstPage = reader.list(project: project, request: InboxListRequest(query: nil, captureSource: nil, collectionStatus: nil, linkedToApplication: nil, limit: 1, offset: 0))
        try require(firstPage.totalMatches == 2 && firstPage.returnedCount == 1 && firstPage.hasMore, "Pagination metadata is incorrect.")
        try require(firstPage.results[0].inboxID == "inbox_0002", "Newest captured_at record must sort first.")
        let secondPage = reader.list(project: project, request: InboxListRequest(query: nil, captureSource: nil, collectionStatus: nil, linkedToApplication: nil, limit: 1, offset: 1))
        try require(secondPage.results[0].inboxID == "inbox_0001" && !secondPage.hasMore, "Stable second-page ordering is incorrect.")

        let query = reader.list(project: project, request: InboxListRequest(query: "平台", captureSource: nil, collectionStatus: nil, linkedToApplication: nil, limit: nil, offset: nil))
        try require(query.results.map(\.inboxID) == ["inbox_0001"], "Company/role query did not filter Inbox summaries.")
        let source = reader.list(project: project, request: InboxListRequest(query: nil, captureSource: .iPhoneOCR, collectionStatus: nil, linkedToApplication: true, limit: nil, offset: nil))
        try require(source.results.map(\.inboxID) == ["inbox_0002"], "Source or linked_to_application filter is incorrect.")
        let empty = reader.list(project: project, request: InboxListRequest(query: "不存在", captureSource: nil, collectionStatus: nil, linkedToApplication: nil, limit: nil, offset: nil))
        try require(empty.totalMatches == 0 && empty.results.isEmpty, "Empty Inbox search must be a normal empty response.")

        let detail = try reader.item(project: project, id: "inbox_0001")
        try require(detail.inboxItem.posting.job.description == "完整原始 JD", "Full posting / JD was not preserved for get_inbox_item.")
        try require(detail.revision?.count == 64, "Inbox content revision must be a SHA-256 digest.")
        try require(!detail.project.projectID.contains("JobPipeline-InboxReadFixture"), "Project summary leaked a local path.")
        do {
            _ = try reader.item(project: project, id: "inbox_9999")
            throw FixtureFailure("Missing Inbox item should return not found.")
        } catch InboxReadError.notFound {
            // Expected.
        }
        let projectID = detail.project.projectID
        let revision = detail.revision!
        let locatorURL = try SafariMCPBridge.validatedSafariTabURL(projectID: projectID, expectedProjectID: projectID, expectedRevision: revision) { detail }
        try require(locatorURL == first.posting.metadata.sourceURL, "Locator did not use the persisted Inbox source URL.")
        do {
            _ = try SafariMCPBridge.validatedSafariTabURL(projectID: projectID, expectedProjectID: "different-project", expectedRevision: revision) {
                throw FixtureFailure("Locator read another project's Inbox.")
            }
            throw FixtureFailure("Locator accepted a different project.")
        } catch SafariMCPBridge.SafariTabLocationError.projectMismatch { }
        do {
            _ = try SafariMCPBridge.validatedSafariTabURL(projectID: projectID, expectedProjectID: projectID, expectedRevision: "obsolete-revision") { detail }
            throw FixtureFailure("Locator accepted a stale revision.")
        } catch SafariMCPBridge.SafariTabLocationError.revisionConflict { }
        let withoutURL = try reader.item(project: project, id: second.id)
        do {
            _ = try SafariMCPBridge.validatedSafariTabURL(projectID: projectID, expectedProjectID: projectID, expectedRevision: withoutURL.revision!) { withoutURL }
            throw FixtureFailure("Locator accepted an Inbox without a source URL.")
        } catch SafariMCPBridge.SafariTabLocationError.invalidSourceURL { }
        print("Inbox read fixture tests passed")
    }

    private static func inboxItem(
        id: String,
        source: InboxCaptureSource,
        capturedAt: String,
        status: InboxCollectionStatus,
        applicationID: String?,
        company: String,
        role: String,
        salary: String?,
        description: String,
        sourceURL: String? = nil
    ) -> JobInboxItem {
        JobInboxItem(
            schemaVersion: "1.0",
            id: id,
            captureSource: source,
            capturedAt: capturedAt,
            collectionStatus: status,
            applicationID: applicationID,
            posting: ApplicationPosting(
                job: PostedJob(title: role, salaryText: salary, locationText: nil, experienceText: nil, educationText: nil, description: description, pageTags: nil),
                company: PostedCompany(name: company, shortName: nil, sizeText: nil, industryText: nil, financingText: nil),
                recruiter: PostedRecruiter(name: nil, title: nil, companyText: nil),
                workplace: PostedWorkplace(addressText: nil),
                metadata: PostingMetadata(sourceURL: sourceURL, extractedAt: capturedAt, status: "success", schemaVersion: "1.0", missingFields: [], errors: [])
            )
        )
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw FixtureFailure(message) }
    }
}

private struct FixtureFailure: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
