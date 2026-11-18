import Foundation

struct JobProject: Hashable {
    let rootURL: URL
    let applications: [JobApplication]
    let events: [JobEvent]

    var displayName: String { rootURL.lastPathComponent }
    var displayPath: String { rootURL.path(percentEncoded: false) }
}
