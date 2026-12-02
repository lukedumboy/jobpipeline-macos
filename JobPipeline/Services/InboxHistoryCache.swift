import Foundation
import Combine

/// This value covers every field used by history matching. It intentionally
/// avoids count-only invalidation so Application status, JD, URL, or recruiter
/// edits refresh the derived display cache as well.
struct InboxHistoryInputSnapshot: Equatable {
    let projectURL: URL
    let items: [JobInboxItem]
    let applications: [JobApplication]
}

@MainActor
final class InboxHistoryCache: ObservableObject {
    @Published private(set) var matches: [JobInboxItem.ID: InboxApplicationHistoryMatchService.Result] = [:]
    @Published private(set) var duplicateCounts: [JobInboxItem.ID: Int] = [:]
    private var snapshot: InboxHistoryInputSnapshot?

    private var applicationsByID: [JobApplication.ID: JobApplication] = [:]

    func linkedApplication(id: JobApplication.ID) -> JobApplication? {
        applicationsByID[id]
    }

    func isCurrent(_ input: InboxHistoryInputSnapshot) -> Bool {
        snapshot == input
    }

    func prepare(_ input: InboxHistoryInputSnapshot) {
        guard !isCurrent(input) else { return }

        var linkCounts: [String: Int] = [:]
        var linksByID: [JobInboxItem.ID: String] = [:]
        for item in input.items {
            guard let url = item.posting.metadata.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty else { continue }
            linkCounts[url, default: 0] += 1
            linksByID[item.id] = url
        }

        applicationsByID = Dictionary(input.applications.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        snapshot = input
        matches = [:]
        duplicateCounts = linksByID.compactMapValues { linkCounts[$0] }
    }

    /// A missing key has not been computed. A stored .none is a completed lookup.
    func match(for item: JobInboxItem) -> InboxApplicationHistoryMatchService.Result {
        if let cached = matches[item.id] { return cached }
        let result = computeMatch(for: item)
        matches[item.id] = result
        return result
    }

    func update(_ input: InboxHistoryInputSnapshot, matching items: [JobInboxItem]) {
        prepare(input)
        let missing = items.filter { matches[$0.id] == nil }
        guard !missing.isEmpty else { return }
        var results = matches
        for item in missing {
            results[item.id] = computeMatch(for: item)
        }
        matches = results
    }

    private func computeMatch(for item: JobInboxItem) -> InboxApplicationHistoryMatchService.Result {
        if let id = item.applicationID, let application = applicationsByID[id] {
            return .exact(application)
        }
        return InboxApplicationHistoryMatchService().match(for: item, in: snapshot?.applications ?? [])
    }
}

/// UI interpretation of an actual link and the optional cached match.
enum InboxHistoryPresentation: Equatable {
    case linked(JobApplication)
    case sameJob(JobApplication)
    case similar([JobApplication])
    case missingLinkedApplication
    case noMatch
    case notComputed

    init(applicationID: JobApplication.ID?, linkedApplication: JobApplication?, match: InboxApplicationHistoryMatchService.Result?) {
        if let applicationID, !applicationID.isEmpty {
            if let linkedApplication, linkedApplication.id == applicationID {
                self = .linked(linkedApplication)
            } else {
                self = .missingLinkedApplication
            }
            return
        }

        switch match {
        case .some(.exact(let application)): self = .sameJob(application)
        case .some(.probable(let applications)): self = .similar(applications)
        case .some(.none): self = .noMatch
        case nil: self = .notComputed
        }
    }
}
