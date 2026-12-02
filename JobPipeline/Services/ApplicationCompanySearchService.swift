import Foundation

/// Read-only company-name matching shared by the Applications quick search and
/// the MCP `search_applications` smart company mode.
struct ApplicationCompanySearchService {
    enum MatchType: String, Codable, Hashable {
        case exact
        case prefix
        case contains
        case fuzzy

        var displayName: String {
            switch self {
            case .exact: "精确匹配"
            case .prefix: "前缀匹配"
            case .contains: "包含匹配"
            case .fuzzy: "可能匹配"
            }
        }
    }

    struct Match: Identifiable, Hashable {
        let application: JobApplication
        let matchedCompanyText: String
        let matchType: MatchType
        let editDistance: Int?
        let score: Int

        var id: JobApplication.ID { application.id }
    }

    func matches(in applications: [JobApplication], query: String) -> [Match] {
        let normalizedQuery = normalize(query)
        guard !normalizedQuery.isEmpty else { return [] }

        return applications.compactMap { application in
            match(for: application, normalizedQuery: normalizedQuery)
        }
        .sorted(by: sortsBefore)
    }

    private func match(for application: JobApplication, normalizedQuery: String) -> Match? {
        let candidates = companyCandidates(for: application)
        let legalSuffixQuery = isOnlyLegalSuffix(normalizedQuery)
        let candidateMatches = candidates.compactMap { candidate in
            match(candidate: candidate, normalizedQuery: normalizedQuery, legalSuffixQuery: legalSuffixQuery)
        }
        guard let best = candidateMatches.max(by: { lhs, rhs in
            lhs.score == rhs.score ? lhs.candidate.original.localizedStandardCompare(rhs.candidate.original) == .orderedDescending : lhs.score < rhs.score
        }) else { return nil }

        return Match(
            application: application,
            matchedCompanyText: best.candidate.original,
            matchType: best.matchType,
            editDistance: best.editDistance,
            score: best.score
        )
    }

    private func companyCandidates(for application: JobApplication) -> [Candidate] {
        [application.posting.company.name, application.posting.company.shortName]
            .compactMap { value -> Candidate? in
                guard let value else { return nil }
                let normalized = normalize(value)
                guard !normalized.isEmpty else { return nil }
                return Candidate(original: value, normalized: normalized, primary: withoutLegalSuffix(normalized))
            }
            .reduce(into: []) { result, candidate in
                if !result.contains(where: { $0.normalized == candidate.normalized }) {
                    result.append(candidate)
                }
            }
    }

    private func match(candidate: Candidate, normalizedQuery: String, legalSuffixQuery: Bool) -> CandidateMatch? {
        let variants = [
            Variant(value: candidate.normalized, isPrimary: false),
            Variant(value: candidate.primary, isPrimary: true),
        ].filter { !$0.value.isEmpty }

        var best: CandidateMatch?
        for variant in variants {
            let proposed: CandidateMatch?
            if variant.value == normalizedQuery {
                proposed = CandidateMatch(candidate: candidate, matchType: .exact, editDistance: nil, score: variant.isPrimary ? 940 : 1_000)
            } else if variant.value.hasPrefix(normalizedQuery) {
                proposed = CandidateMatch(candidate: candidate, matchType: .prefix, editDistance: nil, score: variant.isPrimary ? 760 : 800)
            } else if variant.value.contains(normalizedQuery) {
                let suffixPenalty = legalSuffixQuery ? 500 : 0
                proposed = CandidateMatch(candidate: candidate, matchType: .contains, editDistance: nil, score: (variant.isPrimary ? 560 : 600) - suffixPenalty)
            } else if let distance = boundedSubstringDistance(query: normalizedQuery, candidate: variant.value) {
                proposed = CandidateMatch(candidate: candidate, matchType: .fuzzy, editDistance: distance, score: 300 - distance * 20 - (variant.isPrimary ? 10 : 0))
            } else {
                proposed = nil
            }

            if let proposed, best == nil || isBetter(proposed, than: best!) {
                best = proposed
            }
        }
        return best
    }

    private func isBetter(_ lhs: CandidateMatch, than rhs: CandidateMatch) -> Bool {
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        let leftDistance = lhs.editDistance ?? -1
        let rightDistance = rhs.editDistance ?? -1
        if leftDistance != rightDistance { return leftDistance < rightDistance }
        return lhs.candidate.original.localizedStandardCompare(rhs.candidate.original) == .orderedAscending
    }

    private func sortsBefore(_ lhs: Match, _ rhs: Match) -> Bool {
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        let leftDistance = lhs.editDistance ?? -1
        let rightDistance = rhs.editDistance ?? -1
        if leftDistance != rightDistance { return leftDistance < rightDistance }

        let leftDate = DateOnly.date(from: lhs.application.tracking.lastUpdated ?? "")
        let rightDate = DateOnly.date(from: rhs.application.tracking.lastUpdated ?? "")
        switch (leftDate, rightDate) {
        case let (left?, right?) where left != right:
            return left > right
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            return lhs.application.id.localizedStandardCompare(rhs.application.id) == .orderedDescending
        }
    }

    private func normalize(_ value: String) -> String {
        value
            .precomposedStringWithCompatibilityMapping
            .lowercased()
            .unicodeScalars
            .filter { scalar in
                !CharacterSet.whitespacesAndNewlines.contains(scalar)
                    && !CharacterSet(charactersIn: "-_.·•()（）[]【】").contains(scalar)
            }
            .map(String.init)
            .joined()
    }

    private func withoutLegalSuffix(_ normalized: String) -> String {
        Self.legalSuffixes.first(where: { normalized.hasSuffix($0) })
            .map { String(normalized.dropLast($0.count)) } ?? normalized
    }

    private func isOnlyLegalSuffix(_ normalized: String) -> Bool {
        Self.legalSuffixes.contains(normalized)
    }

    private func boundedSubstringDistance(query: String, candidate: String) -> Int? {
        let maximumDistance: Int
        switch query.count {
        case 0...2: return nil
        case 3...4: maximumDistance = 1
        default: maximumDistance = 2
        }
        guard !candidate.isEmpty else { return nil }

        let queryCharacters = Array(query)
        let candidateCharacters = Array(candidate)
        let minimumLength = max(1, queryCharacters.count - maximumDistance)
        let maximumLength = min(candidateCharacters.count, queryCharacters.count + maximumDistance)
        guard minimumLength <= maximumLength else { return nil }

        var bestDistance: Int?
        for length in minimumLength...maximumLength {
            for start in 0...(candidateCharacters.count - length) {
                let distance = levenshteinDistance(queryCharacters, Array(candidateCharacters[start..<(start + length)]), cutoff: maximumDistance)
                if distance <= maximumDistance, bestDistance.map({ distance < $0 }) ?? true {
                    bestDistance = distance
                }
            }
        }
        return bestDistance
    }

    private func levenshteinDistance(_ lhs: [Character], _ rhs: [Character], cutoff: Int) -> Int {
        var previous = Array(0...rhs.count)
        for (leftIndex, left) in lhs.enumerated() {
            var current = [leftIndex + 1]
            var rowMinimum = current[0]
            for (rightIndex, right) in rhs.enumerated() {
                let substitution = previous[rightIndex] + (left == right ? 0 : 1)
                let value = min(previous[rightIndex + 1] + 1, current[rightIndex] + 1, substitution)
                current.append(value)
                rowMinimum = min(rowMinimum, value)
            }
            if rowMinimum > cutoff { return cutoff + 1 }
            previous = current
        }
        return previous[rhs.count]
    }

    private static let legalSuffixes = ["股份有限公司", "有限责任公司", "有限公司", "股份公司", "公司"]

    private struct Candidate: Hashable {
        let original: String
        let normalized: String
        let primary: String
    }

    private struct Variant {
        let value: String
        let isPrimary: Bool
    }

    private struct CandidateMatch {
        let candidate: Candidate
        let matchType: MatchType
        let editDistance: Int?
        let score: Int
    }
}
