import Foundation

struct ProjectValidator {
    static let requiredRelativePaths = [
        "data/applications.jsonl",
        "data/events.jsonl",
        "schema/application.schema.json",
        "schema/event.schema.json",
    ]

    static func validate(rootURL: URL) throws {
        let fileManager = FileManager.default
        let missing = requiredRelativePaths.filter {
            !fileManager.fileExists(atPath: rootURL.appendingPathComponent($0).path(percentEncoded: false))
        }
        guard missing.isEmpty else {
            throw ProjectError.invalidProject(missing: missing)
        }
    }
}
