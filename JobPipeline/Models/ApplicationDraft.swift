import Foundation

struct ApplicationDraft: Equatable {
    let applicationID: String
    let originalLastUpdated: String?
    let posting: ApplicationPosting
    let postingOrigin: String
    let appliedDate: String?

    private let originalPriority: String
    private let originalStatus: String
    private let originalStage: String?
    private let originalNextFollowUp: String?
    private let originalContactText: String?
    private let originalSourceText: String?
    private let originalRating: String?
    private let originalNotes: String?

    var priority: String
    var status: String
    var stage: String
    var nextFollowUp: String?
    var contactText: String
    var sourceText: String
    var rating: String
    var notes: String

    init(application: JobApplication) {
        applicationID = application.id
        originalLastUpdated = application.lastUpdated
        posting = application.posting
        postingOrigin = application.postingOrigin
        appliedDate = application.appliedDate
        originalPriority = application.priority
        originalStatus = application.status
        originalStage = application.stage
        originalNextFollowUp = application.nextFollowUp
        originalContactText = application.contact
        originalSourceText = application.source
        originalRating = application.assessment.rating
        originalNotes = application.notes
        priority = application.priority
        status = application.status
        stage = application.stage ?? ""
        nextFollowUp = application.nextFollowUp
        contactText = application.contact ?? ""
        sourceText = application.source ?? ""
        rating = application.assessment.rating ?? ""
        notes = application.notes ?? ""
    }

    var company: String { posting.company.name ?? posting.company.shortName ?? "未提供公司" }
    var role: String { posting.job.title ?? "未提供岗位" }
    var city: String? { posting.job.locationText }
    var salary: String? { posting.job.salaryText }

    var changes: ApplicationChanges {
        ApplicationChanges(
            priority: priority == originalPriority ? nil : priority,
            status: status == originalStatus ? nil : status,
            stage: normalized(stage) == originalStage ? .unchanged : .changed(normalized(stage)),
            nextFollowUp: nextFollowUp == originalNextFollowUp ? .unchanged : .changed(nextFollowUp),
            contactText: normalized(contactText) == originalContactText ? .unchanged : .changed(normalized(contactText)),
            sourceText: normalized(sourceText) == originalSourceText ? .unchanged : .changed(normalized(sourceText)),
            rating: normalized(rating) == originalRating ? .unchanged : .changed(normalized(rating)),
            notes: normalized(notes) == originalNotes ? .unchanged : .changed(normalized(notes))
        )
    }

    var isDirty: Bool { !changes.isEmpty }

    private func normalized(_ value: String) -> String? {
        value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
    }
}

enum OptionalFieldChange: Equatable {
    case unchanged
    case changed(String?)
}

struct ApplicationChanges: Equatable {
    let priority: String?
    let status: String?
    let stage: OptionalFieldChange
    let nextFollowUp: OptionalFieldChange
    let contactText: OptionalFieldChange
    let sourceText: OptionalFieldChange
    let rating: OptionalFieldChange
    let notes: OptionalFieldChange

    var isEmpty: Bool {
        priority == nil && status == nil && stage == .unchanged && nextFollowUp == .unchanged && contactText == .unchanged && sourceText == .unchanged && rating == .unchanged && notes == .unchanged
    }
}
