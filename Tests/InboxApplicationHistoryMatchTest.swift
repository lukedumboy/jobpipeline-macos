import Foundation

@main
struct InboxApplicationHistoryMatchTest {
    @MainActor static func main() throws {
        let matcher = InboxApplicationHistoryMatchService()
        let historicalApplication = makeApplication(
            id: "app_7001",
            url: "https://www.zhipin.com/job_detail/shared-job-id.html?securityId=private",
            company: "历史科技有限公司",
            role: "客户成功经理",
            recruiter: "陈女士",
            status: "applied",
            stage: "已打招呼",
            appliedDate: "2026-11-01"
        )
        let mobileInbox = makeInbox(
            url: "https://m.zhipin.com/weijd-job/shared-job-id.html?share=private",
            company: "历史科技有限公司",
            role: "客户成功经理",
            recruiter: "陈女士"
        )
        try requireExact(
            matcher.match(for: mobileInbox, in: [historicalApplication]),
            applicationID: "app_7001",
            status: "applied",
            stage: "已打招呼",
            appliedDate: "2026-11-01"
        )

        let sameCompanyDifferentJob = makeApplication(
            id: "app_7002",
            url: "https://www.zhipin.com/job_detail/different-job-id.html",
            company: "历史科技有限公司",
            role: "另一岗位",
            recruiter: "陈女士",
            status: "applied",
            stage: "已发送简历",
            appliedDate: "2026-11-02"
        )
        try requireNoMatch(matcher.match(for: mobileInbox, in: [sameCompanyDifferentJob]))

        let probableApplication = makeApplication(
            id: "app_7003",
            url: "https://www.zhipin.com/job_detail/probable-different-id.html",
            company: "历史科技有限公司",
            role: "客户成功经理",
            recruiter: "陈女士",
            status: "active",
            stage: "面试中",
            appliedDate: "2026-11-03"
        )
        try requireProbable(matcher.match(for: makeInbox(
            url: "https://www.zhipin.com/job_detail/no-id-match.html",
            company: "历史科技有限公司",
            role: "客户成功经理",
            recruiter: "陈女士"
        ), in: [probableApplication]), applicationID: "app_7003")

        let pointEffectInbox = makeInbox(
            url: "https://www.zhipin.com/job_detail/point-effect-new.html",
            company: "点效广告",
            role: "FDE（前沿部署工程师）",
            recruiter: "张女士",
            description: "负责客户现场的前沿部署、系统集成与问题排查，协同研发团队推进项目落地。"
        )
        let pointEffectApplication = makeApplication(
            id: "app_7010",
            url: "https://www.zhipin.com/job_detail/point-effect-old.html",
            company: "上海点效广告有限公司",
            role: "FDE（前线部署工程师）",
            recruiter: "李先生",
            status: "active",
            stage: "面试中",
            appliedDate: "2026-10-20",
            description: "负责客户现场的前线部署、系统集成与问题排查，协同研发团队推进项目落地。"
        )
        try requireProbable(matcher.match(for: pointEffectInbox, in: [pointEffectApplication]), applicationID: "app_7010")

        let genericDescription = "负责跨团队沟通、推进项目交付、整理日常文档并完成上级安排的其他工作内容。"
        let differentRoleSameCompany = makeApplication(
            id: "app_7011",
            url: "https://www.zhipin.com/job_detail/point-effect-finance.html",
            company: "上海点效广告有限公司",
            role: "财务专员",
            recruiter: "张女士",
            status: "active",
            stage: "已发送简历",
            appliedDate: "2026-10-18",
            description: genericDescription
        )
        try requireNoMatch(matcher.match(for: makeInbox(
            url: "https://www.zhipin.com/job_detail/point-effect-fde.html",
            company: "点效广告",
            role: "FDE（前沿部署工程师）",
            recruiter: "张女士",
            description: genericDescription
        ), in: [differentRoleSameCompany]))

        try requireProbable(matcher.match(for: makeInbox(
            url: "https://www.zhipin.com/job_detail/missing-jd.html",
            company: "历史科技有限公司",
            role: "客户成功经理",
            recruiter: nil
        ), in: [probableApplication]), applicationID: "app_7003")

        let stableCandidateA = makeApplication(
            id: "app_7012",
            url: "https://www.zhipin.com/job_detail/stable-a.html",
            company: "历史科技有限公司",
            role: "客户成功经理",
            recruiter: nil,
            status: "active",
            stage: "已发送简历",
            appliedDate: "2026-10-01",
            lastUpdated: "2026-11-10"
        )
        let stableCandidateB = makeApplication(
            id: "app_7013",
            url: "https://www.zhipin.com/job_detail/stable-b.html",
            company: "历史科技有限公司",
            role: "客户成功经理",
            recruiter: nil,
            status: "active",
            stage: "已发送简历",
            appliedDate: "2026-10-02",
            lastUpdated: "2026-11-20"
        )
        try requireProbableOrder(matcher.match(for: makeInbox(
            url: "https://www.zhipin.com/job_detail/stable-inbox.html",
            company: "历史科技有限公司",
            role: "客户成功经理",
            recruiter: nil
        ), in: [stableCandidateA, stableCandidateB]), applicationIDs: ["app_7013", "app_7012"])

        let updatedApplication = makeApplication(
            id: "app_7001",
            url: "https://www.zhipin.com/job_detail/shared-job-id.html",
            company: "历史科技有限公司",
            role: "客户成功经理",
            recruiter: "陈女士",
            status: "active",
            stage: "面试中",
            appliedDate: "2026-11-01"
        )
        try requireExact(
            matcher.match(for: mobileInbox, in: [updatedApplication]),
            applicationID: "app_7001",
            status: "active",
            stage: "面试中",
            appliedDate: "2026-11-01"
        )

        let rejectedApplication = makeApplication(
            id: "app_7004",
            url: "https://www.zhipin.com/job_detail/rejected-job-id.html",
            company: "历史科技有限公司",
            role: "客户成功经理",
            recruiter: "陈女士",
            status: "rejected",
            stage: "已拒绝",
            appliedDate: "2026-11-04"
        )
        try requireExact(
            matcher.match(for: makeInbox(
                url: "https://m.zhipin.com/weijd-job/rejected-job-id.html?from=share",
                company: "历史科技有限公司",
                role: "客户成功经理",
                recruiter: "陈女士"
            ), in: [rejectedApplication]),
            applicationID: "app_7004",
            status: "rejected",
            stage: "已拒绝",
            appliedDate: "2026-11-04"
        )

        try requireNoMatch(matcher.match(for: makeInbox(
            url: "https://www.zhipin.com/job_detail/unrelated-job.html",
            company: "无关公司",
            role: "无关岗位",
            recruiter: nil
        ), in: [historicalApplication, probableApplication]))

        let root = URL(fileURLWithPath: "/tmp/history-match-fixture")
        let cache = InboxHistoryCache()
        let input = InboxHistoryInputSnapshot(projectURL: root, items: [mobileInbox], applications: [historicalApplication])
        cache.update(input, matching: input.items)
        cache.update(input, matching: input.items)
        let project = JobProject(rootURL: root, applications: [historicalApplication], events: [], inboxItems: [mobileInbox])
        let reader = InboxReadService()
        let request = InboxListRequest(query: nil, captureSource: nil, collectionStatus: nil, linkedToApplication: nil, limit: 20, offset: 0)
        let list = reader.list(project: project, request: request, resolveHistoryMatch: cache.match(for:))
        let detail = try reader.item(project: project, id: mobileInbox.id, resolveHistoryMatch: cache.match(for:))
        precondition(list.results[0].historyMatch == detail.historyMatch, "List and detail history differ")
        precondition(detail.historyMatch.type == "exact" && detail.historyMatch.applications.first?.applicationID == "app_7001", "Exact MCP match missing")
        let json = try JSONEncoder().encode(detail)
        let object = try JSONSerialization.jsonObject(with: json) as! [String: Any]
        precondition((object["history_match"] as? [String: Any])?["type"] as? String == "exact", "Encoded history_match missing")
        cache.update(.init(projectURL: root, items: [mobileInbox], applications: [updatedApplication]), matching: [mobileInbox])
        let updatedProject = JobProject(rootURL: root, applications: [updatedApplication], events: [], inboxItems: [mobileInbox])
        let updated = try reader.item(project: updatedProject, id: mobileInbox.id, resolveHistoryMatch: cache.match(for:))
        precondition(updated.historyMatch.applications.first?.status == "active", "Changed Application status not refreshed")
        let nowRejected = makeApplication(id: "app_7001", url: "https://www.zhipin.com/job_detail/shared-job-id.html", company: "历史科技有限公司", role: "客户成功经理", recruiter: "陈女士", status: "rejected", stage: "已打招呼", appliedDate: "2026-11-01")
        cache.update(.init(projectURL: root, items: [mobileInbox], applications: [nowRejected]), matching: [mobileInbox])
        let rejectedProject = JobProject(rootURL: root, applications: [nowRejected], events: [], inboxItems: [mobileInbox])
        let rejected = try reader.item(project: rejectedProject, id: mobileInbox.id, resolveHistoryMatch: cache.match(for:))
        precondition(rejected.historyMatch.applications.first?.status == "rejected" && rejected.historyMatch.applications.first?.appliedDate == "2026-11-01")
        let exampleData = try JSONEncoder().encode(rejected.historyMatch)
        print("history_match example: \(String(decoding: exampleData, as: UTF8.self))")
        cache.update(.init(projectURL: root, items: [mobileInbox], applications: []), matching: [mobileInbox])
        precondition(cache.matches[mobileInbox.id] == .some(.none), "Deleted Application remains cached")
        cache.update(.init(projectURL: URL(fileURLWithPath: "/tmp/other-project"), items: [pointEffectInbox], applications: [pointEffectApplication]), matching: [pointEffectInbox])
        let probable = InboxHistoryMatch(cache.matches[pointEffectInbox.id] ?? .none)
        precondition(probable.type == "probable" && probable.applications.first?.applicationID == "app_7010", "Project switch or probable match failed")
        let linked = JobInboxItem(schemaVersion: mobileInbox.schemaVersion, id: mobileInbox.id, captureSource: mobileInbox.captureSource, capturedAt: mobileInbox.capturedAt, collectionStatus: mobileInbox.collectionStatus, applicationID: probableApplication.id, posting: mobileInbox.posting)
        cache.update(.init(projectURL: root, items: [linked], applications: [historicalApplication, probableApplication]), matching: [linked])
        precondition(InboxHistoryMatch(cache.matches[linked.id] ?? .none).applications.first?.applicationID == probableApplication.id, "Linked Application must take priority")
        let similar = makeInbox(url: "https://www.zhipin.com/job_detail/stable-inbox.html", company: "历史科技有限公司", role: "客户成功经理", recruiter: nil)
        cache.update(.init(projectURL: root, items: [similar], applications: [stableCandidateA, stableCandidateB]), matching: [similar])
        let multiple = InboxHistoryMatch(cache.matches[similar.id] ?? .none)
        precondition(multiple.applications.map(\.applicationID) == ["app_7013", "app_7012"], "Probable candidates lost or reordered")
        let noCompanyMatch = makeInbox(url: "https://www.zhipin.com/job_detail/different.html", company: "无关公司", role: "FDE（前沿部署工程师）", recruiter: nil)
        cache.update(.init(projectURL: root, items: [noCompanyMatch], applications: [pointEffectApplication]), matching: [noCompanyMatch])
        precondition(cache.matches[noCompanyMatch.id] == .some(.none))
        cache.update(.init(projectURL: root, items: [pointEffectInbox], applications: [pointEffectApplication]), matching: [pointEffectInbox])
        precondition(InboxHistoryMatch(cache.matches[pointEffectInbox.id] ?? .none).type == "probable", "Company enrichment did not invalidate")
        let ignored = makeInbox(url: pointEffectInbox.posting.metadata.sourceURL!, company: "点效广告", role: "FDE（前沿部署工程师）", recruiter: nil, description: pointEffectInbox.posting.job.description, id: "inbox_7002", collectionStatus: .dismissed)
        let unrelated = makeInbox(url: ignored.posting.metadata.sourceURL!, company: "无关公司", role: "财务专员", recruiter: nil, id: "inbox_7003", collectionStatus: .dismissed)
        let partialProject = JobProject(rootURL: root, applications: [pointEffectApplication], events: [], inboxItems: [ignored, unrelated])
        let partialInput = InboxHistoryInputSnapshot(projectURL: root, items: partialProject.inboxItems, applications: partialProject.applications)
        cache.update(partialInput, matching: [])
        precondition(cache.matches.isEmpty && cache.duplicateCounts[ignored.id] == 2, "An empty visible list must not resolve history or change duplicate counts")

        let single = try reader.item(project: partialProject, id: ignored.id, resolveHistoryMatch: cache.match(for:))
        precondition(single.historyMatch.type == "probable" && cache.matches.count == 1)
        precondition(cache.matches[unrelated.id] == nil && single.inboxItem.applicationID == nil)

        cache.update(partialInput, matching: partialProject.inboxItems)
        precondition(InboxHistoryMatch(cache.matches[ignored.id]!) == single.historyMatch)
        precondition(cache.matches[unrelated.id] == .some(.none), "A completed no-match must remain cached")
        let pageRequest = InboxListRequest(query: nil, captureSource: nil, collectionStatus: .dismissed, linkedToApplication: false, limit: 1, offset: 1)
        let coldCache = InboxHistoryCache()
        coldCache.prepare(partialInput)
        let page = reader.list(project: partialProject, request: pageRequest, resolveHistoryMatch: coldCache.match(for:))
        precondition(page.results.map(\.inboxID) == [unrelated.id] && coldCache.matches.count == 1 && coldCache.matches[unrelated.id] == .some(.none))

        let edited = makeInbox(url: pointEffectApplication.posting.metadata.sourceURL!, company: "无关公司", role: "财务专员", recruiter: nil, id: ignored.id, collectionStatus: .dismissed)
        let changedInput = InboxHistoryInputSnapshot(projectURL: root, items: [edited], applications: [pointEffectApplication, historicalApplication])
        cache.prepare(changedInput)
        precondition(cache.matches.isEmpty && cache.duplicateCounts[unrelated.id] == nil && cache.duplicateCounts[edited.id] == 1)
        try requireExact(cache.match(for: edited), applicationID: pointEffectApplication.id, status: "active", stage: "面试中", appliedDate: "2026-10-20")

        let presentationCache = InboxHistoryCache()
        presentationCache.prepare(partialInput)
        func presentation(for item: JobInboxItem) -> InboxHistoryPresentation {
            InboxHistoryPresentation(
                applicationID: item.applicationID,
                linkedApplication: item.applicationID.flatMap { presentationCache.linkedApplication(id: $0) },
                match: presentationCache.matches[item.id]
            )
        }

        precondition(presentation(for: ignored) == .notComputed)
        presentationCache.update(partialInput, matching: [ignored, unrelated])
        precondition(presentation(for: ignored) == .similar([pointEffectApplication]))
        precondition(presentation(for: unrelated) == .noMatch)
        presentationCache.prepare(changedInput)
        precondition(presentation(for: edited) == .notComputed)
        presentationCache.update(changedInput, matching: [edited])
        precondition(presentation(for: edited) == .sameJob(pointEffectApplication))

        let linkedInput = InboxHistoryInputSnapshot(projectURL: root, items: [linked], applications: [historicalApplication, probableApplication])
        presentationCache.update(linkedInput, matching: [linked])
        precondition(presentationCache.matches[linked.id] == .exact(probableApplication))
        precondition(presentation(for: linked) == .linked(probableApplication))
        presentationCache.update(.init(projectURL: root, items: [linked], applications: [historicalApplication]), matching: [linked])
        precondition(presentationCache.matches[linked.id] == .exact(historicalApplication))
        precondition(presentation(for: linked) == .missingLinkedApplication, "An inferred match must not replace a missing linked Application")

        print("Inbox Application history match tests passed")
    }

    private static func makeInbox(url: String, company: String, role: String, recruiter: String?, description: String? = nil, id: String = "inbox_7001", collectionStatus: InboxCollectionStatus = .collected) -> JobInboxItem {
        JobInboxItem(
            schemaVersion: "1.0",
            id: id,
            captureSource: .safariDOM,
            capturedAt: "2026-11-24T10:00:00Z",
            collectionStatus: collectionStatus,
            applicationID: nil,
            posting: posting(url: url, company: company, role: role, recruiter: recruiter, description: description)
        )
    }

    private static func makeApplication(id: String, url: String, company: String, role: String, recruiter: String?, status: String, stage: String, appliedDate: String, description: String? = nil, lastUpdated: String = "2026-11-24") -> JobApplication {
        JobApplication(
            schemaVersion: "2.0",
            id: id,
            postingOrigin: "fixture",
            posting: posting(url: url, company: company, role: role, recruiter: recruiter, description: description),
            assessment: ApplicationAssessment(notes: nil),
            tracking: ApplicationTracking(
                status: status,
                stage: stage,
                priority: "medium",
                appliedDate: appliedDate,
                lastUpdated: lastUpdated,
                nextFollowUp: nil,
                contactText: nil,
                sourceText: "BOSS"
            )
        )
    }

    private static func posting(url: String, company: String, role: String, recruiter: String?, description: String? = nil) -> ApplicationPosting {
        ApplicationPosting(
            job: PostedJob(title: role, salaryText: nil, locationText: nil, experienceText: nil, educationText: nil, description: description, pageTags: nil),
            company: PostedCompany(name: company, shortName: nil, sizeText: nil, industryText: nil, financingText: nil),
            recruiter: PostedRecruiter(name: recruiter, title: nil, companyText: nil),
            workplace: PostedWorkplace(addressText: nil),
            metadata: PostingMetadata(sourceURL: url, extractedAt: nil, status: "success", schemaVersion: "1.0", missingFields: [], errors: [])
        )
    }

    private static func requireExact(_ result: InboxApplicationHistoryMatchService.Result, applicationID: String, status: String, stage: String, appliedDate: String) throws {
        guard case let .exact(application) = result,
              application.id == applicationID,
              application.status == status,
              application.stage == stage,
              application.appliedDate == appliedDate else {
            throw FixtureFailure("Expected exact historical Application match.")
        }
    }

    private static func requireProbable(_ result: InboxApplicationHistoryMatchService.Result, applicationID: String) throws {
        guard case let .probable(applications) = result,
              applications.first?.id == applicationID else {
            throw FixtureFailure("Expected probable historical Application match.")
        }
    }

    private static func requireNoMatch(_ result: InboxApplicationHistoryMatchService.Result) throws {
        guard case .none = result else { throw FixtureFailure("Expected no historical Application match.") }
    }

    private static func requireProbableOrder(_ result: InboxApplicationHistoryMatchService.Result, applicationIDs: [String]) throws {
        guard case let .probable(applications) = result,
              applications.map(\.id) == applicationIDs else {
            throw FixtureFailure("Expected stable probable candidate ordering.")
        }
    }
}

private struct FixtureFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
