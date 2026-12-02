import Foundation

/// Read-only history lookup for Inbox items. It deliberately derives every
/// result from the current project snapshot rather than persisting a second
/// Application relationship on the Inbox record.
struct InboxApplicationHistoryMatchService {
    enum Result: Hashable {
        case exact(JobApplication)
        case probable([JobApplication])
        case none

        var exactApplication: JobApplication? {
            guard case let .exact(application) = self else { return nil }
            return application
        }

        var probableApplications: [JobApplication] {
            guard case let .probable(applications) = self else { return [] }
            return applications
        }
    }

    private let companySearch = ApplicationCompanySearchService()

    func match(for inboxItem: JobInboxItem, in applications: [JobApplication]) -> Result {
        if let linkedApplicationID = inboxItem.applicationID,
           let linkedApplication = applications.first(where: { $0.id == linkedApplicationID }) {
            return .exact(linkedApplication)
        }

        if let inboxJobID = Self.bossJobID(from: inboxItem.posting.metadata.sourceURL),
           let application = applications.first(where: { Self.bossJobID(from: $0.posting.metadata.sourceURL) == inboxJobID }) {
            return .exact(application)
        }

        guard let company = inboxItem.posting.company.name ?? inboxItem.posting.company.shortName else {
            return .none
        }
        let candidates = companySearch.matches(in: applications, query: company)
            .compactMap { companyMatch in
                probableCandidate(for: inboxItem, application: companyMatch.application, companyScore: companyMatch.score)
            }
            .sorted(by: probableCandidatesSortBefore)
            .map(\.application)

        return candidates.isEmpty ? .none : .probable(candidates)
    }

    private func probableCandidate(
        for inboxItem: JobInboxItem,
        application: JobApplication,
        companyScore: Int
    ) -> ProbableCandidate? {
        guard let inboxRole = normalizedText(inboxItem.posting.job.title),
              let applicationRole = normalizedText(application.posting.job.title) else {
            return nil
        }

        let roleSimilarity = characterSimilarity(inboxRole, applicationRole)
        // Most company candidates are unrelated roles. Reject those before
        // normalizing and comparing two potentially long JD strings.
        guard roleSimilarity >= 0.55 else { return nil }

        let sharedTechnicalTerms = technicalTerms(inboxItem.posting.job.title)
            .intersection(technicalTerms(application.posting.job.title))

        // A company match is only a candidate generator. A probable history
        // match must also have a strong role-name signal, or a moderately
        // similar role corroborated by a shared technical abbreviation and JD.
        let hasStrongRoleEvidence = roleSimilarity >= 0.78
        if !hasStrongRoleEvidence, sharedTechnicalTerms.isEmpty {
            return nil
        }

        let descriptionSimilarity = descriptionSimilarity(
            inboxItem.posting.job.description,
            application.posting.job.description
        )
        let hasCorroboratedRoleEvidence = !sharedTechnicalTerms.isEmpty && descriptionSimilarity >= 0.30
        guard hasStrongRoleEvidence || hasCorroboratedRoleEvidence else { return nil }

        let recruiterMatches = matchingRecruiter(
            inboxItem.posting.recruiter.name,
            application.posting.recruiter.name
        )

        let score = Int((roleSimilarity * 1_000).rounded())
            + min(sharedTechnicalTerms.count, 3) * 120
            + Int((descriptionSimilarity * 250).rounded())
            + (recruiterMatches ? 60 : 0)
            + companyScore / 20
        return ProbableCandidate(application: application, score: score)
    }

    private func probableCandidatesSortBefore(_ lhs: ProbableCandidate, _ rhs: ProbableCandidate) -> Bool {
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        let lhsDate = lhs.application.tracking.lastUpdated ?? ""
        let rhsDate = rhs.application.tracking.lastUpdated ?? ""
        if lhsDate != rhsDate { return lhsDate > rhsDate }
        return lhs.application.id.localizedStandardCompare(rhs.application.id) == .orderedAscending
    }

    static func bossJobID(from value: String?) -> String? {
        guard let value,
              let components = URLComponents(string: value),
              let host = components.host?.lowercased(),
              host == "zhipin.com" || host.hasSuffix(".zhipin.com") else {
            return nil
        }

        let path = components.path
        let pattern = #"/(?:job_detail|weijd-job)/([^/?.]+?)(?:\.html)?$"#
        guard let match = path.range(of: pattern, options: .regularExpression) else { return nil }
        let captured = String(path[match])
        return captured
            .replacingOccurrences(of: "/job_detail/", with: "")
            .replacingOccurrences(of: "/weijd-job/", with: "")
            .replacingOccurrences(of: ".html", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizedText(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value
            .precomposedStringWithCompatibilityMapping
            .lowercased()
            .unicodeScalars
            .filter { scalar in
                !CharacterSet.whitespacesAndNewlines.contains(scalar)
                    && !CharacterSet(charactersIn: "-_.·•()（）[]【】").contains(scalar)
            }
            .map(String.init)
            .joined()
        return normalized.isEmpty ? nil : normalized
    }

    private func technicalTerms(_ value: String?) -> Set<String> {
        guard let value else { return [] }
        let range = NSRange(value.startIndex..., in: value)
        let pattern = #"[A-Za-z][A-Za-z0-9+#.]{1,}"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        return Set(expression.matches(in: value, range: range).compactMap { match in
            guard let range = Range(match.range, in: value) else { return nil }
            return String(value[range]).uppercased()
        })
    }

    private func matchingRecruiter(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs = normalizedText(lhs), let rhs = normalizedText(rhs) else { return false }
        return lhs == rhs
    }

    private func descriptionSimilarity(_ lhs: String?, _ rhs: String?) -> Double {
        guard let lhs = normalizedText(lhs), let rhs = normalizedText(rhs), lhs.count >= 24, rhs.count >= 24 else {
            return 0
        }
        return characterSimilarity(lhs, rhs)
    }

    private func characterSimilarity(_ lhs: String, _ rhs: String) -> Double {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        if lhs == rhs { return 1 }
        let lhsTerms = characterBigrams(lhs)
        let rhsTerms = characterBigrams(rhs)
        guard !lhsTerms.isEmpty, !rhsTerms.isEmpty else { return 0 }
        let intersection = lhsTerms.intersection(rhsTerms).count
        return Double(intersection * 2) / Double(lhsTerms.count + rhsTerms.count)
    }

    private func characterBigrams(_ value: String) -> Set<String> {
        let characters = Array(value)
        guard characters.count >= 2 else { return Set(characters.map(String.init)) }
        return Set((0..<(characters.count - 1)).map { "\(characters[$0])\(characters[$0 + 1])" })
    }

    private struct ProbableCandidate {
        let application: JobApplication
        let score: Int
    }
}
