import Foundation

struct JobProject: Hashable {
    let rootURL: URL
    let applications: [JobApplication]
    let events: [JobEvent]
    let inboxItems: [JobInboxItem]
    let careerContext: CareerContextSnapshot?

    init(
        rootURL: URL,
        applications: [JobApplication],
        events: [JobEvent],
        inboxItems: [JobInboxItem] = [],
        careerContext: CareerContextSnapshot? = nil
    ) {
        self.rootURL = rootURL
        self.applications = applications
        self.events = events
        self.inboxItems = inboxItems
        self.careerContext = careerContext
    }

    var displayName: String { rootURL.lastPathComponent }
    var displayPath: String { rootURL.path(percentEncoded: false) }
}
